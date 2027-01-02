// SPDX-License-Identifier: GPL-3.0-only
import Darwin
import Foundation
import KnotNativeCore

/// Answers "is anyone sharing?" on the local network while a number is usable. A
/// reply names this Mac and the public slot; it never carries the number, a token
/// or an invitation, and proves nothing about who sent it.
final class MacHostDiscoveryResponder: @unchecked Sendable {
    static let repliesPerSecond = 10.0

    private let slot: MacHostEnrollmentSlot
    private let hostName: String
    private let port: UInt16
    private let allowLoopback: Bool
    private let queue = DispatchQueue(label: "KnotNativePreview.host-discovery")
    private let lock = NSLock()
    private var source: (any DispatchSourceRead)?
    // Touched on `queue` only.
    private var allowance = MacHostDiscoveryResponder.repliesPerSecond
    private var refilledAt = ContinuousClock.now

    init(slot: MacHostEnrollmentSlot, hostName: String, port: UInt16 = EnrollmentWire.discoveryPort, allowLoopback: Bool = false) throws {
        guard Invitation.validViewerLabel(hostName) else { throw NativeFailure.malformed }
        self.slot = slot; self.hostName = hostName; self.port = port; self.allowLoopback = allowLoopback
    }
    deinit { source?.cancel() }

    /// Binds every interface, because a broadcast is not addressed to one of them.
    /// Like the listeners, it waits out a port that was only just given up.
    func start() async throws -> UInt16 {
        for _ in 1..<MacHostExchangeListener.bindAttempts {
            if let port = try? bind() { return port }
            try await Task.sleep(for: .seconds(MacHostExchangeListener.bindRetrySeconds))
        }
        return try bind()
    }

    private func bind() throws -> UInt16 {
        let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { throw NativeFailure.transport }
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(size); address.sin_family = sa_family_t(AF_INET); address.sin_port = port.bigEndian
        address.sin_addr.s_addr = (allowLoopback ? INADDR_LOOPBACK : INADDR_ANY).bigEndian
        let isBound = fcntl(descriptor, F_SETFL, O_NONBLOCK) >= 0 && withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, size) == 0 && getsockname(descriptor, $0, &size) == 0
            }
        }
        guard isBound else { Darwin.close(descriptor); throw NativeFailure.transport }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setCancelHandler { _ = Darwin.close(descriptor) }
        source.setEventHandler { [weak self] in self?.answer(descriptor) }
        lock.withLock { self.source?.cancel(); self.source = source }
        source.resume()
        return UInt16(bigEndian: address.sin_port)
    }

    func stop() { lock.withLock { source?.cancel(); source = nil } }

    private func answer(_ descriptor: Int32) {
        // Bounded per wake-up, so a flood cannot hold off cancellation.
        for _ in 0..<64 {
            var bytes = [UInt8](repeating: 0, count: 64), peer = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(descriptor, &bytes, bytes.count, 0, $0, &size) }
            }
            guard count >= 0 else { return }
            let octets = withUnsafeBytes(of: peer.sin_addr.s_addr) { Array($0) }
            guard peer.sin_family == sa_family_t(AF_INET),
                  Invitation.isPrivateIPv4(octets.map(String.init).joined(separator: ".")) || (allowLoopback && octets[0] == 127),
                  let reply = Self.reply(to: Data(bytes.prefix(count)), slot: slot.id, hostName: hostName),
                  slot.isAvailable, takeAllowance() else { continue }
            _ = withUnsafePointer(to: peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { target in
                    reply.withUnsafeBytes { sendto(descriptor, $0.baseAddress, $0.count, 0, target, size) }
                }
            }
        }
    }

    /// Nil for anything but an exact query.
    static func reply(to query: Data, slot: Data, hostName: String) -> Data? {
        let prefix = EnrollmentWire.discoveryPrefix
        guard query.count == prefix.count + 16, query.prefix(prefix.count) == prefix else { return nil }
        let reply = try? JSONSerialization.data(withJSONObject: [
            "v": 2, "nonce": Invitation.encodeBase64URL(Data(query.dropFirst(prefix.count))),
            "slot": Invitation.encodeBase64URL(slot), "name": hostName, "port": Int(EnrollmentWire.enrollmentPort)
        ], options: [.sortedKeys])
        return reply.flatMap { $0.count <= 1024 ? $0 : nil }
    }

    private func takeAllowance() -> Bool {
        let now = ContinuousClock.now, elapsed = (now - refilledAt) / .seconds(1)
        allowance = min(Self.repliesPerSecond, allowance + elapsed * Self.repliesPerSecond); refilledAt = now
        guard allowance >= 1 else { return false }
        allowance -= 1
        return true
    }
}
