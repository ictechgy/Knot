// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeCore
import Network

/// One accepted viewer connection: framing, the only writer, and an orderly close.
/// It makes no session decision. Everything here runs on the server's serial
/// queue, which is also where Network delivers its callbacks; that confinement is
/// what makes the unchecked conformance sound.
final class MacHostConnection: @unchecked Sendable {
    /// Long enough for a viewer to read its last packet and hang up first.
    static let lingerSeconds = 1.0

    let peerAddress: String
    let acceptedAt: ContinuousClock.Instant
    var hello: HostHello?
    var onPacket: ((Packet) -> Void)?
    /// A violation by the viewer. The server answers with the code.
    var onViolation: ((HostErrorCode) -> Void)?
    /// Runs once, when the connection is gone for whatever reason.
    var onClosed: (() -> Void)?

    private struct Outgoing: Sendable { let packet: Packet, sent: (@Sendable () -> Void)? }
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let now: @Sendable () -> ContinuousClock.Instant
    private var outgoing: [Outgoing] = []
    private var writeBeganAt: ContinuousClock.Instant?
    private var isReady = false, isRetired = false, isClosed = false

    init(_ connection: NWConnection, peerAddress: String, queue: DispatchQueue,
         now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.connection = connection; self.peerAddress = peerAddress; self.queue = queue; self.now = now
        acceptedAt = now()
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready where !isReady: isReady = true; readHeader()
            case .failed, .cancelled: close()
            default: break
            }
        }
        connection.start(queue: queue)
    }

    /// Packets leave in call order, one at a time. `sent` runs when the network
    /// stack has taken the packet, and never after `retire` or `close`.
    func send(_ packet: Packet, sent: (@Sendable () -> Void)? = nil) {
        guard !isRetired, !isClosed else { return }
        outgoing.append(Outgoing(packet: packet, sent: sent))
        writeNext()
    }

    var hasUnsentPackets: Bool { writeBeganAt != nil || !outgoing.isEmpty }

    /// How long the packet at the front has been waiting for the viewer to read.
    func writeStall(at instant: ContinuousClock.Instant) -> Duration { writeBeganAt.map { instant - $0 } ?? .zero }

    /// Sends `code` as the last packet and then closes. Unsent packets are dropped,
    /// and later input is read and discarded: closing a socket that still holds
    /// unread bytes would reset it and could destroy the error on its way out.
    func retire(_ code: HostErrorCode) {
        guard !isRetired, !isClosed else { return }
        guard isReady else { close(); return }
        isRetired = true
        outgoing = [Outgoing(packet: HostErrorPacket.packet(code), sent: nil)]
        writeNext()
        queue.asyncAfter(deadline: .now() + Self.lingerSeconds) { self.close() }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        outgoing = []; writeBeganAt = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        let closed = onClosed
        onPacket = nil; onViolation = nil; onClosed = nil
        closed?()
    }

    private func writeNext() {
        guard writeBeganAt == nil, !outgoing.isEmpty else { return }
        let next = outgoing.removeFirst(), isLast = isRetired
        writeBeganAt = now()
        connection.send(content: next.packet.encoded, contentContext: isLast ? .finalMessage : .defaultMessage,
                        isComplete: true, completion: .contentProcessed { [self] error in
            guard !isClosed else { return }
            guard error == nil else { close(); return }
            writeBeganAt = nil
            if !isRetired { next.sent?() }
            writeNext()
        })
    }

    // Pending reads keep this object alive, also after the server let go of it.
    private func readHeader() {
        receive(5) { [self] bytes in
            do throws(HostErrorCode) {
                let (kind, size) = try Packet.clientHeader(bytes, expectsHello: hello == nil)
                if size == 0 { deliver(Packet(kind: kind)) }
                else { receive(size) { [self] in deliver(Packet(kind: kind, payload: $0)) } }
            } catch { violate(error) }
        }
    }

    private func deliver(_ packet: Packet) {
        onPacket?(packet)
        if isRetired { discard() } else if !isClosed { readHeader() }
    }

    private func violate(_ code: HostErrorCode) {
        onViolation?(code)
        discard()
    }

    private func receive(_ count: Int, then body: @escaping @Sendable (Data) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [self] data, _, _, error in
            guard !isClosed else { return }
            guard error == nil, let data, data.count == count else { close(); return }
            if isRetired { discard() } else { body(data) }
        }
    }

    private func discard() {
        guard !isClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            guard error == nil, !isComplete, data?.isEmpty == false else { close(); return }
            discard()
        }
    }
}
