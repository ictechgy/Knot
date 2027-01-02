// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import KnotNativeApple
import KnotNativeCore
import Network
import Security

/// Shares this Mac with one viewer at a time over pinned TLS. One instance is one
/// sharing run: `start` once, `stop` once.
///
/// All state is confined to `queue`, which Network, capture and encoder callbacks
/// hop onto; that confinement is what makes the unchecked conformance sound. The
/// public calls are synchronous, so input is already released when `stop` or
/// `setScreenLocked` returns. Construction opens no socket and prompts for nothing.
public final class MacHostServer: @unchecked Sendable {
    static let defaultMediaPort: UInt16 = 48631
    static let helloDeadlineSeconds: Int64 = 10
    static let heartbeatSeconds: Int64 = 2
    static let writeStallSeconds: Int64 = 10
    /// The viewer plus connections that have not proved anything yet.
    static let maximumConnections = 8
    static let defaultVideo = VideoConfiguration(width: 3840, height: 2160, fps: 30, bitrate: 40_000_000)

    public struct ApprovalRequest: Sendable, Equatable {
        public let id: UUID
        /// Claimed by the viewer, not authenticated.
        public let viewerName: String
        public let address: String
    }
    /// Delivered in order on the server's queue. A handler may call back into the
    /// server, but must not block on a thread that is itself waiting for it.
    enum Event: Sendable, Equatable {
        case approvalRequested(ApprovalRequest)
        case streaming(VideoConfiguration)
        /// The viewer is gone and its input is released. Nil if it left on its own.
        case viewerEnded(HostErrorCode?)
        case listenerFailed
    }

    /// Everything that lives and dies with one viewer.
    private final class Session {
        let id = UUID()
        let connection: MacHostConnection
        let hello: HostHello
        var capture: (any MacHostFrameCapturing)?
        var encoder: (any MacHostVideoEncoding)?
        var builder = HostVideoFrameBuilder()
        /// The newest frame not yet known to be encoded.
        var latest: MacHostCapturedFrame?
        var submitted: UInt64 = 0
        var submittedAt: ContinuousClock.Instant?
        var heartbeatAt: ContinuousClock.Instant
        init(connection: MacHostConnection, hello: HostHello, now: ContinuousClock.Instant) {
            self.connection = connection; self.hello = hello; heartbeatAt = now
        }
    }

    private let identity: sec_identity_t
    private let video: VideoConfiguration
    private let bindAddress: IPv4Address
    private let port: NWEndpoint.Port
    private let allowLoopback: Bool
    private let input: any MacHostInputInjecting
    private let power: any MacHostPowerObserving
    private let makeCapture: @Sendable () -> any MacHostFrameCapturing
    private let makeEncoder: @Sendable () -> any MacHostVideoEncoding
    private let now: @Sendable () -> ContinuousClock.Instant
    private let onEvent: @Sendable (Event) -> Void

    private let queue = DispatchQueue(label: "KnotNativePreview.host", qos: .userInteractive)
    private let queueKey = DispatchSpecificKey<Bool>()
    private var machine = HostSessionStateMachine()
    private var listener: NWListener?
    private var ticker: (any DispatchSourceTimer)?
    private var connections: [ObjectIdentifier: MacHostConnection] = [:]
    private var session: Session?
    private var limiter = HostInputRateLimiter()
    private var observedLock = false

    /// Throws `.trust` unless the identity's certificate has exactly the SHA-256
    /// that viewers will be told to pin.
    init(identity: SecIdentity, certificateSHA256: String, video: VideoConfiguration = MacHostServer.defaultVideo,
         bindAddress: IPv4Address = .any, port: UInt16 = MacHostServer.defaultMediaPort, allowLoopback: Bool = false,
         input: any MacHostInputInjecting = MacHostInputSink(), power: any MacHostPowerObserving = MacHostPowerMonitor(),
         makeCapture: @escaping @Sendable () -> any MacHostFrameCapturing = { MacHostScreenCapture() },
         makeEncoder: @escaping @Sendable () -> any MacHostVideoEncoding = { MacHostMediaEncoder() },
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         onEvent: @escaping @Sendable (Event) -> Void) throws {
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate,
              SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map({ String(format: "%02x", $0) }).joined() == certificateSHA256,
              let localIdentity = sec_identity_create(identity) else { throw NativeFailure.trust }
        guard video.isValid else { throw NativeFailure.malformed }
        self.identity = localIdentity; self.video = video; self.bindAddress = bindAddress
        self.port = NWEndpoint.Port(rawValue: port) ?? .any
        self.allowLoopback = allowLoopback; self.input = input; self.power = power
        self.makeCapture = makeCapture; self.makeEncoder = makeEncoder; self.now = now; self.onEvent = onEvent
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit {
        ticker?.cancel(); listener?.cancel()
        session?.capture?.stop(); session?.encoder?.stop()
        input.stop(); power.setKeepAwake(false)
        for connection in connections.values { queue.async { connection.close() } }
    }

    // MARK: Control

    /// Returns the port once viewers can connect.
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            let gate = CompletionGate<UInt16>(continuation)
            queue.async { [self] in
                guard listener == nil, machine.keepsRegisteredWaiting else { gate.finish(.failure(NativeFailure.state)); return }
                do { try listen(gate) } catch { gate.finish(.failure(NativeFailure.transport)); stop() }
            }
        }
    }

    /// Publishes one single-use token for the next viewer.
    func issueGrant(token: Data, lifetimeSeconds: Int64, preauthorized: Bool) throws {
        try onQueue { try machine.issueGrant(token: token, lifetimeSeconds: lifetimeSeconds, preauthorized: preauthorized, now: now()) }
    }
    func revokeGrant() { onQueue { machine.revokeGrant() } }

    /// Answers one specific request, so a stale prompt cannot approve someone else.
    func respondToApproval(_ id: UUID, allow: Bool) {
        onQueue {
            guard let session, session.id == id, machine.state == .waitingApproval, !machine.isApproved else { return }
            guard allow else { end(machine.decline() ?? .declined); return }
            do throws(HostErrorCode) { try machine.approve(now: now()); prepareMedia(session) } catch { end(error) }
        }
    }

    /// Locking ends only the connected viewer. The listener stays open and answers
    /// `busy`, so a viewer can come back as soon as the screen is unlocked.
    func setScreenLocked(_ locked: Bool) {
        onQueue { if let code = machine.setScreenLocked(locked) { end(code) } }
    }

    func stop() {
        onQueue {
            let code = machine.stop()
            if session != nil { end(code ?? .closed) }
            ticker?.cancel(); ticker = nil
            listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil
            listener?.cancel(); listener = nil
            for connection in Array(connections.values) { connection.retire(.closed) }
            input.stop()
            power.setKeepAwake(false)
        }
    }

    private func onQueue<T>(_ body: () throws -> T) rethrows -> T {
        DispatchQueue.getSpecific(key: queueKey) == true ? try body() : try queue.sync(execute: body)
    }

    // MARK: Listening

    private func listen(_ gate: CompletionGate<UInt16>) throws {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = false
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(bindAddress), port: port)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            if let self { admit(connection) } else { connection.cancel() }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard let port = listener?.port?.rawValue, ticker == nil else { return }
                observeScreenLock()
                power.setKeepAwake(true)
                startTicker()
                gate.finish(.success(port))
            case .failed:
                let wasStarting = gate.finish(.failure(NativeFailure.transport))
                stop()
                if !wasStarting { onEvent(.listenerFailed) }
            default: break
            }
        }
        self.listener = listener
        gate.armDeadline(after: 5, on: queue) { [weak self] in self?.stop() }
        listener.start(queue: queue)
    }

    /// The source address of a viewer that may talk to this host, or nil. It gates
    /// admission only; the token is what authenticates.
    static func admittedAddress(_ endpoint: NWEndpoint, allowLoopback: Bool) -> String? {
        guard case .hostPort(.ipv4(let address), _) = endpoint else { return nil }
        let text = address.rawValue.map(String.init).joined(separator: ".")
        return Invitation.isPrivateIPv4(text) || (allowLoopback && address.isLoopback) ? text : nil
    }

    private func admit(_ incoming: NWConnection) {
        guard machine.keepsRegisteredWaiting, connections.count < Self.maximumConnections,
              let address = Self.admittedAddress(incoming.endpoint, allowLoopback: allowLoopback) else {
            incoming.cancel(); return
        }
        let connection = MacHostConnection(incoming, peerAddress: address, queue: queue, now: now)
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connection.onPacket = { [weak self, unowned connection] in self?.receive($0, from: connection) }
        connection.onViolation = { [weak self, unowned connection] in self?.reject(connection, $0) }
        connection.onClosed = { [weak self] in
            guard let self else { return }
            connections[key] = nil
            if let session, ObjectIdentifier(session.connection) == key { end(nil) }
        }
        connection.start()
    }

    // MARK: Viewer

    private func receive(_ packet: Packet, from connection: MacHostConnection) {
        do {
            guard connection.hello == nil else { try receiveInput(packet, from: connection); return }
            let hello = try HostHello(packet.payload)
            observeScreenLock()
            try machine.claim(hello.token, now: now())
            connection.hello = hello
            let session = Session(connection: connection, hello: hello, now: now())
            self.session = session
            limiter = HostInputRateLimiter()
            if machine.isApproved { prepareMedia(session) }
            else { onEvent(.approvalRequested(ApprovalRequest(id: session.id, viewerName: hello.name, address: connection.peerAddress))) }
        } catch { reject(connection, error as? HostErrorCode ?? .protocol) }
    }

    private func receiveInput(_ packet: Packet, from connection: MacHostConnection) throws {
        guard session?.connection === connection else { return }
        let received = try HostClientPacket(packet), instant = now()
        guard limiter.admit(now: instant) else { throw HostErrorCode.input }
        machine.noteClientActivity(now: instant)
        if machine.state == .streaming { try input.accept(received); return }
        // A waiting viewer sends these on its own. Nothing is held yet to release.
        guard received == .heartbeat || received == .releaseAll else { throw HostErrorCode.protocol }
    }

    private func reject(_ connection: MacHostConnection, _ code: HostErrorCode) {
        if session?.connection === connection { end(code) } else { connection.retire(code) }
    }

    /// The only way a viewer's session ends. Input goes first, so nothing stays
    /// pressed while the rest winds down. Nil means the connection is already gone.
    private func end(_ code: HostErrorCode?) {
        guard let ended = session else { return }
        session = nil
        input.stop()
        ended.capture?.stop()
        ended.encoder?.stop()
        machine.clientDisconnected()
        if let code { ended.connection.retire(code) }
        onEvent(.viewerEnded(code))
    }

    // MARK: Media

    private func prepareMedia(_ session: Session) {
        // Starting capture can take a while, so restart the viewer's silence budget.
        sendHeartbeat(session)
        let capture = makeCapture(), id = session.id, video = video
        session.capture = capture
        let hop = hop
        Task {
            let started: Result<MacHostCaptureSource, HostErrorCode>
            do throws(HostErrorCode) {
                started = .success(try await capture.start(video, onFrame: { frame in
                    hop { $0.captured(frame, id) }
                }, onEnd: {
                    hop { if $0.session?.id == id { $0.end(.capture) } }
                }))
            } catch { started = .failure(error) }
            hop { $0.captureStarted(started, id) }
        }
    }

    /// Brings a callback from another thread onto `queue` without keeping the server alive.
    private var hop: @Sendable (@escaping @Sendable (MacHostServer) -> Void) -> Void {
        { [weak self] body in
            guard let self else { return }
            queue.async { body(self) }
        }
    }

    private func captureStarted(_ result: Result<MacHostCaptureSource, HostErrorCode>, _ id: UUID) {
        guard let session, session.id == id else { return }
        var failure = HostErrorCode.capture
        do {
            let source = try result.get()
            failure = .encoder
            let encoder = makeEncoder()
            session.encoder = encoder
            let hop = hop
            try encoder.start(source.video) { sample in hop { $0.encoded(sample, id) } }
            let ready = try HostReadyOffer(video: source.video, for: session.hello).packet()
            try input.start(bounds: source.bounds)
            // The state changes with the packet order: whatever ends this viewer from
            // here on reaches it after Ready.
            try machine.beginStreaming(now: now())
            session.connection.send(ready) { [weak self] in self?.encodeLatest() }
            onEvent(.streaming(source.video))
        } catch { end(error as? HostErrorCode ?? failure) }
    }

    private func captured(_ frame: MacHostCapturedFrame, _ id: UUID) {
        guard let session, session.id == id, frame.captureMicroseconds > max(session.submitted, session.latest?.captureMicroseconds ?? 0) else { return }
        session.latest = frame
        encodeLatest()
    }

    /// Encodes the next frame only once the previous one has left, so a slow network
    /// skips captures instead of queueing them. An encoded frame is never skipped.
    private func encodeLatest() {
        guard let session, machine.state == .streaming, !session.connection.hasUnsentPackets, let encoder = session.encoder,
              let frame = session.latest, frame.captureMicroseconds > session.submitted else { return }
        do {
            try encoder.encode(frame.pixels, captureMicroseconds: frame.captureMicroseconds, forceIDR: false)
            session.submitted = frame.captureMicroseconds; session.submittedAt = now()
        } catch NativeFailure.saturated {
            // Stays in `latest` and is retried after the next send or tick.
        } catch { end(.encoder) }
    }

    private func encoded(_ result: Result<MacHostEncodedSample, NativeFailure>, _ id: UUID) {
        guard let session, session.id == id else { return }
        guard let sample = try? result.get(),
              let packet = try? session.builder.packet(sample.frame, captureMicroseconds: sample.captureMicroseconds) else {
            end(.encoder); return
        }
        if session.latest?.captureMicroseconds == sample.captureMicroseconds { session.latest = nil }
        session.connection.send(packet) { [weak self] in self?.encodeLatest() }
    }

    // MARK: Time

    private func startTicker() {
        let ticker = DispatchSource.makeTimerSource(queue: queue)
        ticker.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(25))
        ticker.setEventHandler { [weak self] in self?.tick() }
        self.ticker = ticker
        ticker.resume()
    }

    private func tick() {
        let instant = now()
        observeScreenLock()
        for connection in Array(connections.values) where connection.hello == nil
            && instant - connection.acceptedAt >= .seconds(Self.helloDeadlineSeconds) { connection.retire(.timeout) }
        if let code = machine.evaluate(now: instant) { end(code) }
        guard let session else { return }
        guard session.connection.writeStall(at: instant) < .seconds(Self.writeStallSeconds) else { end(.timeout); return }
        // One heartbeat waiting behind a slow write is enough.
        if instant - session.heartbeatAt >= .seconds(Self.heartbeatSeconds), !session.connection.hasUnsentPackets { sendHeartbeat(session) }
        // The encoder may drop a frame without a sample. On an unchanged screen no
        // newer one would follow, so offer the same image again.
        if let frame = session.latest, frame.captureMicroseconds == session.submitted,
           let submittedAt = session.submittedAt, instant - submittedAt >= .milliseconds(500) {
            session.latest = MacHostCapturedFrame(pixels: frame.pixels, captureMicroseconds: frame.captureMicroseconds + 1)
        }
        encodeLatest()
    }

    private func sendHeartbeat(_ session: Session) {
        session.heartbeatAt = now()
        session.connection.send(Packet(kind: .hostHeartbeat)) { [weak self] in self?.encodeLatest() }
    }

    /// Follows the login session by its changes only, so it never overrides an
    /// explicit `setScreenLocked`. This also covers a missed notification.
    private func observeScreenLock() {
        let locked = power.isScreenLocked()
        guard locked != observedLock else { return }
        observedLock = locked
        setScreenLocked(locked)
    }
}
