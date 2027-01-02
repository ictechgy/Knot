// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public enum MobileScenePhase: Sendable, Equatable { case active, inactive, background }

/// What the app does when iOS moves it between the foreground and the background.
/// The mobile counterpart of the Mac viewer's sleep and wake handling: leaving
/// closes the session, and only a saved host may come back without being asked.
public struct MobileLifecycleStateMachine: Sendable, Equatable {
    public enum Effect: Sendable, Equatable { case releaseInput, resumeInput, suspendAndReleaseInput, reconnectNow }
    public enum Recovery: Sendable, Equatable {
        case none
        /// Connected to, or retrying, this saved host.
        case current(hostID: String)
        /// The background interrupted this saved host.
        case suspended(hostID: String)
    }

    public private(set) var phase: MobileScenePhase = .active
    public private(set) var recovery: Recovery = .none
    public var autoReconnect: Bool { didSet { if !autoReconnect { recovery = .none } } }

    public init(autoReconnect: Bool = true) { self.autoReconnect = autoReconnect }

    public var recoveryHostID: String? {
        switch recovery {
        case .none: nil
        case .current(let id), .suspended(let id): id
        }
    }
    /// `savedHostID` is nil for a one-time invitation, which nothing can renew.
    public mutating func sessionStarted(savedHostID: String?) {
        recovery = autoReconnect ? savedHostID.map { .current(hostID: $0) } ?? .none : .none
    }
    /// The person disconnected, removed the host, or the host is no longer trusted.
    public mutating func clearRecovery() { recovery = .none }

    public mutating func enter(_ next: MobileScenePhase) -> [Effect] {
        guard next != phase else { return [] }
        let previous = phase
        phase = next
        switch next {
        case .inactive: return previous == .active ? [.releaseInput] : [] // Otherwise on the way back.
        case .background:
            if case .current(let id) = recovery { recovery = .suspended(hostID: id) }
            return [.suspendAndReleaseInput]
        case .active:
            guard case .suspended(let id) = recovery else { return [.resumeInput] }
            recovery = .current(hostID: id)
            return [.reconnectNow]
        }
    }
}

/// The same waiting times as the Mac viewer.
public enum MobileSessionDeadlines {
    public static let approvalSeconds: Int64 = 125
    public static let firstImageSeconds: Int64 = 15
    public static let videoControlSeconds: Int64 = 30
    public static let approvalSilenceSeconds: Int64 = 65
    public static let silenceSeconds: Int64 = 10
    public static let reconnectDelays: [Int64] = [1, 2, 4, 8, 16, 30]

    public static func silence(awaitingApproval: Bool, videoControlPending: Bool) -> Duration {
        .seconds(awaitingApproval ? approvalSilenceSeconds : videoControlPending ? videoControlSeconds : silenceSeconds)
    }
    public static func reconnectDelay(attempt: Int) -> Duration {
        .seconds(reconnectDelays[min(max(0, attempt), reconnectDelays.count - 1)])
    }
}

public enum MobileNetworkClass: String, Sendable, Equatable, CaseIterable {
    case lanWifi, tailscaleWifi, cellular5G, constrained

    /// Low Data Mode wins over everything, and a personal hotspot counts as cellular.
    public static func classify(hostAddress: String, usesCellular: Bool, isExpensive: Bool, isConstrained: Bool) -> MobileNetworkClass {
        if isConstrained { return .constrained }
        if usesCellular || isExpensive { return .cellular5G }
        return hostAddress.hasPrefix("100.") ? .tailscaleWifi : .lanWifi
    }
    /// The picture this connection can carry comfortably.
    public var recommended: VideoConfiguration {
        switch self {
        case .lanWifi: VideoConfiguration(width: 1920, height: 1080, fps: 60, bitrate: 18_000_000)
        case .tailscaleWifi: VideoConfiguration(width: 1920, height: 1080, fps: 30, bitrate: 10_000_000)
        case .cellular5G, .constrained: VideoConfiguration(width: 1280, height: 720, fps: 30, bitrate: 4_000_000)
        }
    }
    /// What may go on the wire. Hosts accept only 1080p, 1440p or 4K as the upper
    /// bound, so 720p is asked for as 1080p at the 720p frame rate and bitrate.
    public var requestedProfile: VideoConfiguration {
        let target = recommended
        return VideoConfiguration(width: max(1920, target.width), height: max(1080, target.height), fps: target.fps, bitrate: target.bitrate)
    }
}

/// Decides when to ask the host for another profile: one request at a time, no more
/// often than the host allows, and never the same refused profile again.
public struct MobileBandwidthAdapter: Sendable, Equatable {
    public static let cooldownSeconds: Int64 = 2
    public private(set) var pending: VideoControlRequest?
    private var ceiling: VideoConfiguration?
    private var settled: VideoConfiguration?
    private var requestID: UInt64 = 0
    private var notBefore: ContinuousClock.Instant?

    public init() {}

    /// The first `actual` is what the person at the host chose to share, so no later
    /// network ever asks for more frames or more bits than that.
    public mutating func request(for network: MobileNetworkClass, actual: VideoConfiguration,
                                 now: ContinuousClock.Instant) -> VideoControlRequest? {
        let start = ceiling ?? actual, wanted = network.requestedProfile
        ceiling = start
        let target = VideoConfiguration(width: wanted.width, height: wanted.height, fps: start.fps > 30 ? wanted.fps : 30,
                                        bitrate: min(start.bitrate, wanted.bitrate))
        guard pending == nil, requestID < UInt64.max, target != settled, notBefore.map({ now >= $0 }) ?? true else { return nil }
        if settled == nil, actual.width <= target.width, actual.height <= target.height,
           actual.fps <= target.fps, actual.bitrate <= target.bitrate { return nil }
        guard let request = try? VideoControlRequest(operation: .profile, requestID: requestID + 1, profile: target) else { return nil }
        requestID += 1; pending = request
        return request
    }
    /// The session already checked this status against the request it answers.
    public mutating func accept(_ status: VideoControlStatus, now: ContinuousClock.Instant) {
        guard let pending, status.requestID == pending.requestID, status.outcome != .preparing else { return }
        self.pending = nil; notBefore = now + .seconds(Self.cooldownSeconds)
        if status.reason != .busy { settled = pending.profile }
    }
}
