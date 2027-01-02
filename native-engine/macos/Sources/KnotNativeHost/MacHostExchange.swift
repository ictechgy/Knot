// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeApple
import KnotNativeCore
import Network
import Security

/// One accepted connection that carries a short request/response exchange, unlike
/// the long-lived media connection. The listener's deadline cancels the socket,
/// which fails whatever read or send is pending; no call has its own timer.
final class MacHostExchange: @unchecked Sendable {
    static let lingerSeconds = 1.0

    let peerAddress: String
    /// The address the peer reached this Mac at. Only this one is known to work
    /// for it, so it is the one an invitation has to name.
    let localAddress: String
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var hasReplied = false

    fileprivate init(_ connection: NWConnection, peerAddress: String, localAddress: String, queue: DispatchQueue) {
        self.connection = connection; self.peerAddress = peerAddress; self.localAddress = localAddress; self.queue = queue
    }

    func read(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if error == nil, let data, data.count == count { continuation.resume(returning: data) }
                else { continuation.resume(throwing: NativeFailure.transport) }
            }
        }
    }

    /// `isLast` also ends the stream, so the peer sees a complete reply.
    func send(_ data: Data, isLast: Bool = false) async throws {
        if isLast { lock.withLock { hasReplied = true } }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, contentContext: isLast ? .finalMessage : .defaultMessage, isComplete: true,
                            completion: .contentProcessed { error in
                if error == nil { continuation.resume() } else { continuation.resume(throwing: NativeFailure.transport) }
            })
        }
    }

    /// After a last reply the peer gets a moment to read it and hang up. Closing
    /// over unread bytes would reset the socket and could destroy the reply.
    fileprivate func finish() {
        guard lock.withLock({ hasReplied }) else { connection.cancel(); return }
        queue.asyncAfter(deadline: .now() + Self.lingerSeconds) { [connection] in connection.cancel() }
        discard()
    }

    private func discard() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [self] data, _, isComplete, error in
            if error != nil || isComplete || data?.isEmpty != false { connection.cancel() } else { discard() }
        }
    }
}

/// Accepts private peers and runs one handler per connection, each within a fixed
/// deadline. It is plain TCP, or TLS when given an identity. Construction opens no
/// socket; `start` and `stop` happen once each.
///
/// State is confined to `queue`, which is also where Network calls back; that is
/// what makes the unchecked conformance sound.
final class MacHostExchangeListener: @unchecked Sendable {
    typealias Handler = @Sendable (MacHostExchange) async -> Void
    static let deadlineSeconds = 10.0
    static let maximumConnections = 8
    /// A listener that was just cancelled frees its port a few milliseconds later.
    static let bindAttempts = 5, bindRetrySeconds = 0.05

    private let bindAddress: IPv4Address
    private let port: NWEndpoint.Port
    private let allowLoopback: Bool
    private let identity: sec_identity_t?
    private let handler: Handler
    private let onFailure: @Sendable () -> Void
    private let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<Bool>()
    private var listener: NWListener?
    /// Answered by whichever comes first: ready, a failure or `stop`.
    private var starting: CompletionGate<UInt16>?
    private var hasStarted = false, isReady = false, bindFailures = 0
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    /// `onFailure` reports a listener that died by itself after it had started.
    init(label: String, bindAddress: IPv4Address, port: UInt16, allowLoopback: Bool, identity: SecIdentity? = nil,
         onFailure: @escaping @Sendable () -> Void = {}, handler: @escaping Handler) throws {
        if let identity {
            guard let local = sec_identity_create(identity) else { throw NativeFailure.trust }
            self.identity = local
        } else { self.identity = nil }
        self.bindAddress = bindAddress; self.port = NWEndpoint.Port(rawValue: port) ?? .any
        self.allowLoopback = allowLoopback; self.onFailure = onFailure; self.handler = handler
        queue = DispatchQueue(label: label, qos: .userInitiated)
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit {
        listener?.cancel()
        for connection in connections.values { connection.cancel() }
    }

    /// Returns the port once peers can connect.
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            let gate = CompletionGate<UInt16>(continuation)
            queue.async { [self] in
                guard !hasStarted else { gate.finish(.failure(NativeFailure.state)); return }
                hasStarted = true; starting = gate
                do { try listen(gate) } catch { stop() }
            }
        }
    }

    /// Takes no new connection, but lets a reply that is under way finish.
    func stopAccepting() {
        onQueue {
            hasStarted = true
            listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil
            listener?.cancel(); listener = nil
            starting?.finish(.failure(NativeFailure.transport)); starting = nil
        }
    }

    func stop() {
        onQueue {
            stopAccepting()
            for connection in connections.values { connection.cancel() }
        }
    }

    private func onQueue(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) == true { body() } else { queue.sync(execute: body) }
    }

    private func listen(_ gate: CompletionGate<UInt16>) throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let tls = identity.map { identity in
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
            sec_protocol_options_set_local_identity(options.securityProtocolOptions, identity)
            return options
        }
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
                guard let port = listener?.port?.rawValue else { return }
                isReady = true
                gate.finish(.success(port)); starting = nil
            case .failed(.posix(.EADDRINUSE)) where !isReady && bindFailures + 1 < Self.bindAttempts:
                bindFailures += 1
                listener?.cancel()
                queue.asyncAfter(deadline: .now() + Self.bindRetrySeconds) { [weak self] in
                    // `stop` may have come first.
                    guard let self, self.listener != nil else { return }
                    do { try listen(gate) } catch { stop() }
                }
            case .failed:
                let failedLater = isReady
                stop()
                if failedLater { onFailure() }
            default: break
            }
        }
        self.listener = listener
        gate.armDeadline(after: 5, on: queue) { [weak self] in self?.stop() }
        listener.start(queue: queue)
    }

    private func admit(_ connection: NWConnection) {
        guard listener != nil, connections.count < Self.maximumConnections,
              let peer = MacHostServer.admittedAddress(connection.endpoint, allowLoopback: allowLoopback) else {
            connection.cancel(); return
        }
        let key = ObjectIdentifier(connection), handler = handler, queue = queue
        connections[key] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let connection else { return }
            switch state {
            case .ready:
                guard let local = connection.currentPath?.localEndpoint,
                      let address = MacHostServer.admittedAddress(local, allowLoopback: true) else { connection.cancel(); return }
                let exchange = MacHostExchange(connection, peerAddress: peer, localAddress: address, queue: queue)
                Task { await handler(exchange); exchange.finish() }
            case .failed: connection.cancel()
            case .cancelled:
                connection.stateUpdateHandler = nil
                self?.connections[key] = nil
            default: break
            }
        }
        queue.asyncAfter(deadline: .now() + Self.deadlineSeconds) { [weak connection] in connection?.cancel() }
        connection.start(queue: queue)
    }
}
