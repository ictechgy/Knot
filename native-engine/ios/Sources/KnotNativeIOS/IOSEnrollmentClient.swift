// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeCore
import Network

/// What the person chose: a host, its 8-digit number, and whether to come back later.
struct IOSPairingRequest: Sendable, Equatable {
    enum Host: Sendable, Equatable { case found(EnrollmentCandidate), address(String) }
    let host: Host
    let code: String
    let remembers: Bool
}

/// A host that proved over SPAKE2 that it shows the same number.
struct IOSEnrolledHost: Sendable, Equatable {
    /// From discovery. Unlike the invitation it is not authenticated.
    let name: String
    let invitation: Invitation
}

extension Invitation {
    /// Grouped the way the Mac host shows it.
    var fingerprint: String {
        stride(from: 0, to: 16, by: 4).map { String(certificateSHA256.dropFirst($0).prefix(4)).uppercased() }.joined(separator: " ")
    }
}

/// Finds hosts that show a number, and trades the number for one media invitation.
/// Wire-compatible with the Mac and Windows hosts. Every failure is an
/// `EnrollmentFailure`, and building a client opens nothing.
struct IOSEnrollmentClient: Sendable {
    struct Network: Sendable {
        var enrollmentPort = EnrollmentWire.enrollmentPort
        var discoveryPort = EnrollmentWire.discoveryPort
        /// Sends everything to 127.0.0.1. The wire never names a loopback address, so
        /// the host there goes by `advertisedAddress`, as in `MacHostStack.Network`.
        var allowLoopback = false
        var advertisedAddress: String?
    }
    /// One budget for the whole exchange, the same as on both hosts.
    static let exchangeBudget = Duration.seconds(10)

    private let network: Network
    init(network: Network = Network()) { self.network = network }

    /// Everyone nearby that is showing a number, or only the host at `address`. The
    /// reply carries no certificate: a host's fingerprint is known after the number.
    func discover(address: String? = nil) async throws -> [EnrollmentCandidate] {
        try await IOSHostDiscovery(network: network, address: address).run()
    }

    func enroll(_ request: IOSPairingRequest, viewerName: String) async throws -> IOSEnrolledHost {
        let password = try EnrollmentWire.password(request.code), candidate: EnrollmentCandidate
        switch request.host {
        case .found(let found): candidate = found
        case .address(let address):
            guard let found = try await discover(address: address).first else { throw EnrollmentFailure.transport }
            candidate = found
        }
        do { return try await exchange(candidate, password: password, viewerName: viewerName) } catch {
            if Task.isCancelled { throw EnrollmentFailure.cancelled }
            if let failure = error as? EnrollmentFailure { throw failure }
            throw error as? NativeFailure == .transport ? EnrollmentFailure.transport : .invalidMessage
        }
    }

    private func exchange(_ candidate: EnrollmentCandidate, password: Data, viewerName: String) async throws -> IOSEnrolledHost {
        guard let address = network.allowLoopback ? .loopback : IPv4Address(candidate.address),
              let port = NWEndpoint.Port(rawValue: network.enrollmentPort) else { throw EnrollmentFailure.invalidTarget }
        let began = ContinuousClock.now
        let confirmation = try EnrollmentWire.confirm(slot: candidate.slot, name: viewerName)
        let crypto = try PairingCryptoSession(server: false, password: password, slot: candidate.slot)
        defer { crypto.close() }
        // Plain TCP on purpose: SPAKE2 protects it, and it never becomes the media connection.
        let wire = Wire(stream: IOSStreamConnection(to: .hostPort(host: .ipv4(address), port: port), queue: DispatchQueue(label: "KnotNativeIOS.enrollment")),
                        deadline: began + Self.exchangeBudget)
        return try await withTaskCancellationHandler {
            defer { wire.stream.close() }
            try await wire.stream.start(seconds: wire.remaining() / .seconds(1))
            let hello = try EnrollmentFrame(kind: .clientHello, payload: EnrollmentWire.hello(slot: candidate.slot, message: crypto.message))
            try await wire.send(EnrollmentWire.preamble + hello.encoded)
            let answer = try EnrollmentWire.serverMessage(await wire.receive(.serverHello), slot: candidate.slot)
            let sealed = try Self.authenticated { try crypto.process(answer); return try crypto.seal(kind: 3, plaintext: confirmation) }
            try await wire.send(EnrollmentFrame(kind: .clientConfirm, payload: sealed).encoded)
            let offered = try await wire.receive(.serverOffer)
            // Opening the offer is what proves that the host knows the number too.
            let offer = try EnrollmentOffer(Self.authenticated { try crypto.open(kind: 4, sealed: offered) }, candidate: candidate)
            guard .now < began + .milliseconds(offer.ttlMilliseconds) else { throw EnrollmentFailure.expired }
            return IOSEnrolledHost(name: candidate.name, invitation: offer.invitation)
        } onCancel: { wire.stream.close() }
    }

    private static func authenticated<Value>(_ body: () throws -> Value) throws -> Value {
        do { return try body() } catch { throw EnrollmentFailure.authentication }
    }

    private struct Wire: Sendable {
        let stream: IOSStreamConnection, deadline: ContinuousClock.Instant

        func remaining() throws -> Duration {
            let left = deadline - .now
            guard left > .zero else { throw EnrollmentFailure.transport }
            return left
        }
        func send(_ bytes: Data) async throws { try await stream.write(bytes, seconds: remaining() / .seconds(1)) }
        func receive(_ expected: EnrollmentFrame.Kind) async throws -> Data {
            let (kind, length) = try EnrollmentFrame.header(await stream.readExactly(5, timeout: remaining()))
            let payload = try await stream.readExactly(length, timeout: remaining())
            if kind == .error { throw try EnrollmentWire.serverError(payload) }
            guard kind == expected else { throw EnrollmentFailure.invalidMessage }
            return payload
        }
    }
}
