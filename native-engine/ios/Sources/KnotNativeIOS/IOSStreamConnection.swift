// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeCore
import Network

/// One fresh TCP connection, with or without TLS, and a wall-clock deadline on every
/// call. What may go over it is up to the caller.
final class IOSStreamConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let operations: IOSPendingOperations

    /// `operations` lets a TLS verify block end the handshake with its own reason.
    init(to endpoint: NWEndpoint, tls: NWProtocolTLS.Options? = nil, queue: DispatchQueue, operations: IOSPendingOperations = IOSPendingOperations()) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true // Pointer packets are tiny and must not wait for an ACK.
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = false
        connection = NWConnection(to: endpoint, using: parameters)
        self.queue = queue; self.operations = operations
    }

    func start(seconds: Double) async throws {
        do {
            try await operation(seconds: seconds) { (operation: IOSPendingOperation<Void>) in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: operation.finish(.success(()))
                    case .failed, .cancelled: operation.finish(.failure(NativeFailure.transport))
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
        } catch { close(); throw error }
    }

    /// The deadline covers the whole message, so a peer that trickles bytes cannot
    /// stretch it.
    func readExactly(_ count: Int, timeout: Duration) async throws -> Data {
        let deadline = ContinuousClock.now + timeout
        var bytes = Data()
        bytes.reserveCapacity(count)
        while bytes.count < count {
            let remaining = (deadline - ContinuousClock.now) / .seconds(1), missing = count - bytes.count
            guard remaining > 0 else { close(); throw NativeFailure.transport }
            bytes.append(try await operation(seconds: remaining) { (operation: IOSPendingOperation<Data>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: min(65_536, missing)) { data, _, _, _ in
                    operation.finish(data.flatMap { $0.isEmpty ? nil : .success($0) } ?? .failure(NativeFailure.transport))
                }
            })
        }
        return bytes
    }

    func write(_ bytes: Data, seconds: Double) async throws {
        try await operation(seconds: seconds) { (operation: IOSPendingOperation<Void>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                operation.finish(error == nil ? .success(()) : .failure(NativeFailure.transport))
            })
        }
    }

    /// Synchronous and final: every pending and later call fails at once.
    func close() {
        operations.failAll(.transport)
        connection.cancel()
    }

    private func operation<Value: Sendable>(seconds: Double, _ begin: (IOSPendingOperation<Value>) -> Void) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            let pending = IOSPendingOperation(continuation)
            guard operations.add(pending) else { return }
            pending.expire(after: seconds, on: queue) { [weak self] in self?.close() }
            begin(pending)
        }
    }
}

private protocol IOSCancellable: AnyObject, Sendable {
    var isFinished: Bool { get }
    func fail(_ failure: NativeFailure)
}

/// Resumes its continuation exactly once, whichever of the network, the deadline and
/// `close()` comes first.
private final class IOSPendingOperation<Value: Sendable>: IOSCancellable, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?
    private var timer: DispatchSourceTimer?
    init(_ continuation: CheckedContinuation<Value, any Error>) { self.continuation = continuation }

    var isFinished: Bool { lock.withLock { continuation == nil } }
    func expire(after seconds: Double, on queue: DispatchQueue, _ onExpiry: @escaping @Sendable () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { [weak self] in if self?.finish(.failure(NativeFailure.transport)) == true { onExpiry() } }
        lock.withLock { if continuation != nil { self.timer = timer } }
        timer.resume()
    }
    @discardableResult func finish(_ result: Result<Value, any Error>) -> Bool {
        let (waiting, timer) = lock.withLock {
            defer { continuation = nil; self.timer = nil }
            return (continuation, self.timer)
        }
        timer?.cancel()
        waiting?.resume(with: result)
        return waiting != nil
    }
    func fail(_ failure: NativeFailure) { finish(.failure(failure)) }
}

/// At most a handshake, one read and one write at a time. The first failure is
/// permanent and is the one every later caller sees.
final class IOSPendingOperations: @unchecked Sendable {
    private let lock = NSLock()
    private var failure: NativeFailure?
    private var pending: [any IOSCancellable] = []

    fileprivate func add(_ operation: any IOSCancellable) -> Bool {
        let refused: NativeFailure? = lock.withLock {
            pending.removeAll { $0.isFinished }
            if let failure { return failure }
            guard pending.count < 3 else { return .state }
            pending.append(operation)
            return nil
        }
        if let refused { operation.fail(refused) }
        return refused == nil
    }
    func failAll(_ reason: NativeFailure) {
        let (waiting, cause) = lock.withLock {
            if failure == nil { failure = reason }
            defer { pending = [] }
            return (pending, failure ?? reason)
        }
        for operation in waiting { operation.fail(cause) }
    }
}
