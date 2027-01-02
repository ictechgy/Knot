// SPDX-License-Identifier: GPL-3.0-only
import Darwin
import Foundation
import KnotNativeCore
import Security

/// One search that the person started. It asks by UDP three times, because the first
/// question is lost while iOS is still asking for local network access. Nothing in a
/// question or a reply is secret, and no reply proves who sent it.
///
/// The socket and everything after `lock` belongs to `queue`, which is what makes the
/// unchecked conformance sound.
final class IOSHostDiscovery: @unchecked Sendable {
    static let questions = 3, interval = Duration.seconds(1)

    private let network: IOSEnrollmentClient.Network
    /// Nil asks the whole network.
    private let address: String?
    private let queue = DispatchQueue(label: "KnotNativeIOS.discovery")
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[EnrollmentCandidate], any Error>?
    private var isOver = false
    private var reader: (any DispatchSourceRead)?, timer: (any DispatchSourceTimer)?
    private var found: [String: EnrollmentCandidate] = [:]
    private var asked = 0, hasSent = false

    init(network: IOSEnrollmentClient.Network, address: String?) { self.network = network; self.address = address }

    /// Call once. An address that answers ends the search at once.
    func run() async throws -> [EnrollmentCandidate] {
        if let address, !Invitation.isPrivateIPv4(address) { throw EnrollmentFailure.invalidTarget }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let isCancelled = lock.withLock { if !isOver { self.continuation = continuation }; return isOver }
                if isCancelled { continuation.resume(throwing: EnrollmentFailure.cancelled) } else { queue.async { self.begin() } }
            }
        } onCancel: { finish(.failure(.cancelled)) }
    }

    private func begin() {
        var nonce = Data(count: 16)
        guard !lock.withLock({ isOver }) else { return }
        guard nonce.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }) == errSecSuccess,
              let query = try? EnrollmentWire.discoveryQuery(nonce: nonce) else { return finish(.failure(.transport)) }
        let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { return finish(.failure(.transport)) }
        var broadcast: Int32 = 1, target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); target.sin_family = sa_family_t(AF_INET)
        target.sin_port = network.discoveryPort.bigEndian
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) >= 0,
              setsockopt(descriptor, SOL_SOCKET, SO_BROADCAST, &broadcast, socklen_t(MemoryLayout<Int32>.size)) == 0,
              inet_pton(AF_INET, network.allowLoopback ? "127.0.0.1" : address ?? "255.255.255.255", &target.sin_addr) == 1 else {
            Darwin.close(descriptor); return finish(.failure(.transport))
        }
        let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        reader.setCancelHandler { _ = Darwin.close(descriptor) }
        reader.setEventHandler { [weak self, nonce] in self?.receive(descriptor, nonce: nonce) }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: Self.interval / .seconds(1))
        timer.setEventHandler { [weak self, target] in self?.ask(descriptor, query, target) }
        self.reader = reader; self.timer = timer
        reader.resume(); timer.resume()
    }

    private func ask(_ descriptor: Int32, _ query: Data, _ target: sockaddr_in) {
        guard asked < Self.questions else {
            // A list that is empty because iOS let nothing out is a failure, not an answer.
            return finish(hasSent ? .success(found.values.sorted { ($0.name, $0.address) < ($1.name, $1.address) }) : .failure(.transport))
        }
        asked += 1
        let sent = withUnsafePointer(to: target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { to in
                query.withUnsafeBytes { sendto(descriptor, $0.baseAddress, $0.count, 0, to, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        if sent == query.count { hasSent = true }
    }

    private func receive(_ descriptor: Int32, nonce: Data) {
        // Bounded per wake-up, so a flood cannot hold off the timer or a cancellation.
        for _ in 0..<64 {
            var bytes = [UInt8](repeating: 0, count: 1025), peer = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(descriptor, &bytes, bytes.count, 0, $0, &size) }
            }
            guard count >= 0 else { return }
            guard (1...1024).contains(count), peer.sin_family == sa_family_t(AF_INET), let source = source(peer),
                  address == nil || address == source,
                  let host = try? EnrollmentWire.discoveryReply(Data(bytes.prefix(count)), nonce: nonce, sourceIPv4: source),
                  found[host.id] != nil || found.count < EnrollmentWire.candidateLimit else { continue }
            found[host.id] = host
            if address != nil { return finish(.success([host])) }
        }
    }
    private func source(_ peer: sockaddr_in) -> String? {
        let octets = withUnsafeBytes(of: peer.sin_addr.s_addr) { Array($0) }
        if network.allowLoopback { return octets[0] == 127 ? address ?? network.advertisedAddress : nil }
        return octets.map(String.init).joined(separator: ".")
    }

    private func finish(_ result: Result<[EnrollmentCandidate], EnrollmentFailure>) {
        let waiting = lock.withLock { defer { continuation = nil; isOver = true }; return continuation }
        queue.async {
            self.timer?.cancel(); self.timer = nil
            self.reader?.cancel(); self.reader = nil
        }
        waiting?.resume(with: result.mapError { $0 })
    }
}
