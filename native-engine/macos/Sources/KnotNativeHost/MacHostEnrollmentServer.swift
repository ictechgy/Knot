// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeApple
import KnotNativeCore
import Network
import Security
import Synchronization

/// What the enrollment wire may answer with. Mirrors `EnrollmentProtocol.Error`
/// in the Windows host; a cause never travels beyond one of these words.
enum MacHostEnrollmentRefusal: String, Error, Sendable {
    case auth, expired, busy, `protocol`, closed

    init(_ error: any Error) {
        self = switch error {
        case let refusal as MacHostEnrollmentRefusal: refusal
        case HostErrorCode.busy: .busy
        case HostErrorCode.expired: .expired
        case HostErrorCode.closed: .closed
        default: .protocol
        }
    }
}

/// One single-use number. It is never logged, advertised or persisted.
final class MacHostEnrollmentSlot: Sendable {
    static let lifetimeSeconds: Int64 = 120
    static let maximumAttempts = 5

    let id: Data
    let code: String
    let createdAt: ContinuousClock.Instant
    private struct State { var attempts = 0, isBusy = false, isSpent = false }
    private let state = Mutex(State())
    private let now: @Sendable () -> ContinuousClock.Instant

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) throws {
        var bytes = Data(count: 16)
        guard bytes.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }) == errSecSuccess else {
            throw NativeFailure.trust
        }
        id = bytes
        // The system generator is a CSPRNG and `random(in:)` is unbiased.
        code = String(format: "%08d", UInt32.random(in: 0..<100_000_000))
        createdAt = now(); self.now = now
    }

    private var isInTime: Bool { (.zero..<Duration.seconds(Self.lifetimeSeconds)).contains(now() - createdAt) }
    var isAvailable: Bool { state.withLock { !$0.isSpent && $0.attempts < Self.maximumAttempts && isInTime } }

    /// Every connection counts, also one that says nothing.
    func begin() throws(MacHostEnrollmentRefusal) {
        let refusal: MacHostEnrollmentRefusal? = state.withLock {
            if $0.isBusy { return .busy }
            guard !$0.isSpent, $0.attempts < Self.maximumAttempts, isInTime else { return .expired }
            $0.attempts += 1; $0.isBusy = true
            return nil
        }
        if let refusal { throw refusal }
    }
    func finishAttempt() { state.withLock { $0.isBusy = false } }

    /// Spends the number on what `issue` returns. If `issue` throws it stays usable.
    func spend<Grant: Sendable>(_ issue: () throws -> Grant) throws -> Grant {
        try state.withLock {
            guard $0.isBusy, !$0.isSpent, isInTime else { throw MacHostEnrollmentRefusal.expired }
            let grant = try issue()
            $0.isSpent = true
            return grant
        }
    }
    func revoke() { state.withLock { $0.isSpent = true } }
}

/// Provisions one viewer with one media invitation, after it proved over SPAKE2
/// that it knows the number on this screen. One instance serves one number; the
/// port is open only while that number can still be used.
final class MacHostEnrollmentServer: Sendable {
    static let defaultPort = EnrollmentWire.enrollmentPort

    enum End: Sendable, Equatable {
        case delivered
        /// The number is spent, but its offer probably did not arrive.
        case undelivered
        case expired, attemptsExhausted, failed
    }
    struct Request: Sendable {
        /// Claimed by the viewer, which has proved only that it knows the number.
        let viewerName: String
        let peerAddress: String, localAddress: String
    }

    let slot: MacHostEnrollmentSlot
    private let listener: MacHostExchangeListener
    private let exchange: Exchange

    /// `issue` returns the full invitation text for the next viewer. It runs only
    /// after the number is authenticated, and its error is what the viewer gets.
    init(slot: MacHostEnrollmentSlot, bindAddress: IPv4Address = .any, port: UInt16 = MacHostEnrollmentServer.defaultPort,
         allowLoopback: Bool = false,
         makeCrypto: @escaping @Sendable (Data, Data) throws -> any EnrollmentCryptography = {
             try PairingCryptoSession(server: true, password: $0, slot: $1)
         },
         issue: @escaping @Sendable (Request) throws -> String, onEnd: @escaping @Sendable (End) -> Void) throws {
        self.slot = slot
        let exchange = Exchange(slot: slot, makeCrypto: makeCrypto, issue: issue, onEnd: onEnd)
        self.exchange = exchange
        listener = try MacHostExchangeListener(
            label: "KnotNativePreview.host-enrollment", bindAddress: bindAddress, port: port, allowLoopback: allowLoopback,
            onFailure: { exchange.end(.failed) }, handler: { await exchange.run($0) })
        exchange.retireListener.withLock { $0 = { [weak listener] in listener?.stopAccepting() } }
    }

    deinit { slot.revoke() }

    func start() async throws -> UInt16 {
        let port = try await listener.start()
        let remaining = slot.createdAt + .seconds(MacHostEnrollmentSlot.lifetimeSeconds) - .now
        exchange.expiry.withLock { expiry in
            expiry = Task { [exchange] in
                guard (try? await Task.sleep(for: remaining)) != nil else { return }
                exchange.end(.expired)
            }
        }
        return port
    }

    /// Ends the number without reporting it; the caller already knows.
    func stop() { exchange.cancel(); listener.stop() }

    private final class Exchange: Sendable {
        let slot: MacHostEnrollmentSlot
        let makeCrypto: @Sendable (Data, Data) throws -> any EnrollmentCryptography
        let issue: @Sendable (Request) throws -> String
        let onEnd: Mutex<(@Sendable (End) -> Void)?>
        let retireListener = Mutex<(@Sendable () -> Void)?>(nil)
        let expiry = Mutex<Task<Void, Never>?>(nil)

        init(slot: MacHostEnrollmentSlot, makeCrypto: @escaping @Sendable (Data, Data) throws -> any EnrollmentCryptography,
             issue: @escaping @Sendable (Request) throws -> String, onEnd: @escaping @Sendable (End) -> Void) {
            self.slot = slot; self.makeCrypto = makeCrypto; self.issue = issue; self.onEnd = Mutex(onEnd)
        }

        func cancel() {
            slot.revoke()
            onEnd.withLock { $0 = nil }
            expiry.withLock { $0?.cancel(); $0 = nil }
        }
        func end(_ reason: End) {
            let report = onEnd.withLock { current in defer { current = nil }; return current }
            cancel()
            retireListener.withLock { $0 }?()
            report?(reason)
        }

        func run(_ peer: MacHostExchange) async {
            do { try slot.begin() } catch { await refuse(peer, error); return }
            var isSpent = false
            do {
                try await authenticate(peer, isSpent: &isSpent)
                slot.finishAttempt()
                end(.delivered)
            } catch {
                await refuse(peer, MacHostEnrollmentRefusal(error))
                slot.finishAttempt()
                // A spent number is never retried, whatever went wrong after it.
                if isSpent { end(.undelivered) } else if !slot.isAvailable { end(.attemptsExhausted) }
            }
        }

        private func authenticate(_ peer: MacHostExchange, isSpent: inout Bool) async throws {
            guard try await peer.read(EnrollmentWire.preamble.count) == EnrollmentWire.preamble else {
                throw MacHostEnrollmentRefusal.protocol
            }
            let hello = try await frame(.clientHello, from: peer)
            guard hello.prefix(16) == slot.id else { throw MacHostEnrollmentRefusal.auth }
            let crypto = try makeCrypto(EnrollmentWire.password(slot.code), slot.id)
            defer { crypto.close() }
            try await peer.send(EnrollmentFrame(kind: .serverHello, payload: EnrollmentWire.hello(slot: slot.id, message: crypto.message)).encoded)
            try crypto.process(Data(hello.dropFirst(16)))
            // Processing succeeds for any number. Only an opened confirmation proves it.
            let sealed = try await frame(.clientConfirm, from: peer)
            guard let confirmation = try? crypto.open(kind: EnrollmentFrame.Kind.clientConfirm.rawValue, sealed: sealed) else {
                throw MacHostEnrollmentRefusal.auth
            }
            let name = try viewerName(confirmation)
            let request = Request(viewerName: name, peerAddress: peer.peerAddress, localAddress: peer.localAddress)
            let issuedAt = ContinuousClock.now
            let invitation = try slot.spend { try issue(request) }
            isSpent = true
            let plaintext = try offer(invitation, issuedAt: issuedAt)
            let payload = try crypto.seal(kind: EnrollmentFrame.Kind.serverOffer.rawValue, plaintext: plaintext)
            try await peer.send(EnrollmentFrame(kind: .serverOffer, payload: payload).encoded, isLast: true)
        }

        private func frame(_ expected: EnrollmentFrame.Kind, from peer: MacHostExchange) async throws -> Data {
            let (kind, length) = try EnrollmentFrame.header(await peer.read(5))
            guard kind == expected else { throw MacHostEnrollmentRefusal.protocol }
            return try await peer.read(length)
        }

        /// This host shares no files, so it accepts either scope and grants none.
        private func viewerName(_ confirmation: Data) throws -> String {
            let json = try StrictJSON.object(confirmation, keys: ["v", "slot", "name", "permissions"], limit: 484)
            let name = try json.string("name")
            guard try json.integer("v") == 2, try EnrollmentWire.identifier(json.string("slot")) == slot.id,
                  try ["screen,input", "screen,input,files"].contains(json.string("permissions")),
                  Invitation.validViewerLabel(name) else { throw MacHostEnrollmentRefusal.protocol }
            return name
        }

        private func offer(_ invitation: String, issuedAt: ContinuousClock.Instant) throws -> Data {
            var grant = Data(count: 16)
            guard grant.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }) == errSecSuccess else {
                throw MacHostEnrollmentRefusal.closed
            }
            let age = (ContinuousClock.now - issuedAt).components
            let remaining = Int(MacHostGrants.lifetimeSeconds - age.seconds) * 1000 - Int(age.attoseconds / 1_000_000_000_000_000)
            guard (1...30_000).contains(remaining) else { throw MacHostEnrollmentRefusal.expired }
            return try JSONSerialization.data(withJSONObject: [
                "v": 2, "slot": Invitation.encodeBase64URL(slot.id), "grant": Invitation.encodeBase64URL(grant),
                "invitation": invitation, "ttlMs": remaining
            ], options: [.sortedKeys, .withoutEscapingSlashes])
        }

        private func refuse(_ peer: MacHostExchange, _ refusal: MacHostEnrollmentRefusal) async {
            guard let frame = try? EnrollmentFrame(kind: .error, payload: Data("{\"code\":\"\(refusal.rawValue)\"}".utf8)) else { return }
            try? await peer.send(frame.encoded, isLast: true)
        }
    }
}
