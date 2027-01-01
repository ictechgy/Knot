// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Pure lifecycle of one macOS host run. It owns no socket, timer or capture:
/// the caller passes the time in and acts on what comes back.
///
/// A returned `HostErrorCode` means the connected viewer's session just ended.
/// The caller sends that code, closes only that connection and releases input.
/// The registered-device listener stays open in every state except `.stopped`.
public struct HostSessionStateMachine: Sendable {
    public static let approvalTimeoutSeconds: Int64 = 60
    public static let clientSilenceSeconds: Int64 = 10
    public static let maximumGrantSeconds: Int64 = 120

    public typealias Instant = ContinuousClock.Instant

    public enum State: Sendable, Equatable {
        /// Listening. A claim needs a live grant.
        case idle
        /// Token consumed; waiting for consent, then for media to start.
        case waitingApproval
        case streaming
        /// The screen is locked. Every request is answered with a transient `busy`.
        case lockedBusy
        /// Terminal. The user ended sharing.
        case stopped
    }

    private struct Grant: Sendable {
        let token: Data
        let issuedAt: Instant
        let lifetime: Duration
        let preauthorized: Bool
        // A clock that went backwards expires the grant rather than extending it.
        func isLive(at now: Instant) -> Bool { now >= issuedAt && now - issuedAt < lifetime }
    }

    public private(set) var state: State
    public private(set) var isApproved = false
    private var grant: Grant?
    private var stageBeganAt: Instant?
    private var lastClientActivity: Instant?

    public init(screenLocked: Bool = false) { state = screenLocked ? .lockedBusy : .idle }

    public var keepsRegisteredWaiting: Bool { state != .stopped }
    public var hasClient: Bool { state == .waitingApproval || state == .streaming }

    /// Publishes one single-use token. `preauthorized` is for a peer that already
    /// proved itself (number enrollment or a saved device) and needs no prompt.
    public mutating func issueGrant(
        token: Data, lifetimeSeconds: Int64, preauthorized: Bool, now: Instant
    ) throws {
        guard token.count == HostHello.tokenBytes, (1...Self.maximumGrantSeconds).contains(lifetimeSeconds) else {
            throw NativeFailure.malformed
        }
        switch state {
        case .stopped: throw HostErrorCode.closed
        case .lockedBusy, .waitingApproval, .streaming: throw HostErrorCode.busy
        case .idle: break
        }
        if let grant, grant.isLive(at: now) { throw HostErrorCode.busy }
        grant = Grant(token: token, issuedAt: now, lifetime: .seconds(lifetimeSeconds), preauthorized: preauthorized)
    }

    public mutating func revokeGrant() { grant = nil }

    /// Consumes the grant. A wrong token leaves it for its real owner, and a
    /// locked screen answers before the token is looked at, so neither burns it.
    public mutating func claim(_ candidate: Data, now: Instant) throws(HostErrorCode) {
        switch state {
        case .stopped: throw .closed
        case .lockedBusy: throw .busy
        case .idle, .waitingApproval, .streaming: break
        }
        guard let grant else { throw .auth }
        guard grant.isLive(at: now) else { self.grant = nil; throw .expired }
        guard Self.constantTimeEqual(grant.token, candidate) else { throw .auth }
        self.grant = nil
        state = .waitingApproval; isApproved = grant.preauthorized; stageBeganAt = now
    }

    /// Starts the media-initialization stage with a fresh budget of its own.
    /// Throws `.timeout` when the budget is already spent; that ends the client.
    public mutating func approve(now: Instant) throws(HostErrorCode) {
        try requireWaiting()
        guard !isApproved else { return }
        if let code = evaluate(now: now) { throw code }
        isApproved = true; stageBeganAt = now
    }

    public mutating func decline() -> HostErrorCode? {
        guard state == .waitingApproval, !isApproved else { return nil }
        return endClient(.declined)
    }

    /// Call when Ready has been written. The silence budget starts here, since a
    /// viewer does not send heartbeats before it.
    public mutating func beginStreaming(now: Instant) throws(HostErrorCode) {
        try requireWaiting()
        guard isApproved else { throw .declined }
        if let code = evaluate(now: now) { throw code }
        state = .streaming; lastClientActivity = now; stageBeganAt = nil
    }

    public mutating func noteClientActivity(now: Instant) {
        guard state == .streaming, let last = lastClientActivity else { return }
        lastClientActivity = max(last, now)
    }

    /// Ends a client that outlived its stage budget or went silent.
    public mutating func evaluate(now: Instant) -> HostErrorCode? {
        if state == .waitingApproval, let stageBeganAt, now - stageBeganAt >= .seconds(Self.approvalTimeoutSeconds) {
            return endClient(.timeout)
        }
        if state == .streaming, let lastClientActivity, now - lastClientActivity >= .seconds(Self.clientSilenceSeconds) {
            return endClient(.timeout)
        }
        return nil
    }

    /// Locking ends a connected viewer but never the run. The code is the one its
    /// reconnect policy treats as transient in that phase: `busy` before the
    /// first image and `capture` after it.
    public mutating func setScreenLocked(_ locked: Bool) -> HostErrorCode? {
        guard state != .stopped, locked != (state == .lockedBusy) else { return nil }
        guard locked else { state = .idle; return nil }
        let code: HostErrorCode? = switch state {
        case .waitingApproval: endClient(.busy)
        case .streaming: endClient(.capture)
        default: nil
        }
        state = .lockedBusy
        return code
    }

    /// The viewer's connection closed or failed on its own.
    public mutating func clientDisconnected() { if hasClient { _ = endClient(.closed) } }

    public mutating func stop() -> HostErrorCode? {
        let code = hasClient ? endClient(.closed) : nil
        state = .stopped; grant = nil
        return code
    }

    private func requireWaiting() throws(HostErrorCode) {
        switch state {
        case .waitingApproval: return
        case .lockedBusy: throw .busy
        case .idle, .streaming, .stopped: throw .closed
        }
    }

    private mutating func endClient(_ code: HostErrorCode) -> HostErrorCode {
        state = .idle; isApproved = false; stageBeganAt = nil; lastClientActivity = nil
        return code
    }

    /// The length is public (always 32); the contents take the same time to
    /// compare wherever they differ.
    static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return false }
        return lhs.withUnsafeBytes { left in
            rhs.withUnsafeBytes { right in timingsafe_bcmp(left.baseAddress!, right.baseAddress!, left.count) == 0 }
        }
    }
}
