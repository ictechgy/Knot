// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import KnotNativeCore
import Network
import Security

/// One fresh connection. The session runs exactly one reader and one writer on it.
protocol IOSNativeChannel: AnyObject, Sendable {
    func start() async throws
    func readExactly(_ count: Int, timeout: Duration) async throws -> Data
    func send(_ packet: Packet) async throws
    /// Synchronous and final: every pending and later call fails at once.
    func close()
}

/// The exact leaf certificate plus the OS checks for validity, server purpose and
/// name, decided offline. No other anchor, no network fetch and no remembered trust.
enum IOSCertificatePin {
    static let serverName = "knot-native"

    /// Nil when the peer is the pinned host. A matching pin never overrides the OS
    /// certificate policy, and the two refusals stay distinct.
    static func failure(_ trust: SecTrust, expectedPin: String) -> NativeFailure? {
        // Replacing the policy comes first: it would reset the offline option.
        guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, serverName as CFString)) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return .certificatePolicy }
        let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
        guard digest == expectedPin else { return .certificatePinMismatch }
        guard SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else { return .certificatePolicy }
        return nil
    }
}

final class IOSPinnedTLSChannel: IOSNativeChannel, Sendable {
    static let connectSeconds = 10.0, writeSeconds = 10.0
    static let maximumRead = 4_194_304, maximumWrite = 4096
    private let stream: IOSStreamConnection

    convenience init(invitation: Invitation) throws {
        try self.init(address: invitation.address, port: invitation.port, pin: invitation.certificateSHA256)
    }
    /// Only private and Tailscale IPv4 addresses. There is no host name to resolve.
    convenience init(address: String, port: UInt16, pin: String) throws {
        guard Invitation.isPrivateIPv4(address), let host = IPv4Address(address),
              let port = NWEndpoint.Port(rawValue: port) else { throw NativeFailure.malformed }
        self.init(endpoint: .hostPort(host: .ipv4(host), port: port), pin: pin)
    }
    init(endpoint: NWEndpoint, pin: String) {
        let tls = NWProtocolTLS.Options(), operations = IOSPendingOperations(), queue = DispatchQueue(label: "KnotNativeIOS.tls")
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, IOSCertificatePin.serverName)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let failure = IOSCertificatePin.failure(sec_trust_copy_ref(trust).takeRetainedValue(), expectedPin: pin)
            // Network may keep waiting after a refused peer, so end the handshake
            // here with the real reason instead of a later timeout.
            if let failure { operations.failAll(failure) }
            complete(failure == nil)
        }, queue)
        stream = IOSStreamConnection(to: endpoint, tls: tls, queue: queue, operations: operations)
    }

    func start() async throws { try await stream.start(seconds: Self.connectSeconds) }
    func readExactly(_ count: Int, timeout: Duration) async throws -> Data {
        guard (0...Self.maximumRead).contains(count), timeout > .zero else { throw NativeFailure.oversized }
        return try await stream.readExactly(count, timeout: timeout)
    }
    func send(_ packet: Packet) async throws {
        guard packet.payload.count <= Self.maximumWrite else { throw NativeFailure.oversized }
        try await stream.write(packet.encoded, seconds: Self.writeSeconds)
    }
    func close() { stream.close() }
}

enum IOSIncoming: Sendable {
    case ready(Ready)
    case video(VideoPacket)
    case videoControl(VideoControlStatus)
    case quality(fps: Int, bitrate: Int)
    case hostError(String)
    /// Heartbeats, and replies to features this viewer never asks for.
    case other
}

/// The sole reader. It validates order and contents off the main actor, before
/// anything reaches the screen.
actor IOSPacketReader {
    private let channel: any IOSNativeChannel
    private var state = ReceiveState(videoControlVersion: 1, capabilitiesVersion: 1)
    private var failed = false
    init(channel: any IOSNativeChannel) { self.channel = channel }

    /// The writer registers a request here right before it sends it.
    func expect(_ request: VideoControlRequest) throws { try state.expectVideoControl(request) }

    func next(timeout: Duration) async throws -> IOSIncoming {
        guard !failed else { throw NativeFailure.state }
        do {
            let (kind, size) = try Packet.serverHeader(await channel.readExactly(5, timeout: timeout))
            let packet = Packet(kind: kind, payload: try await channel.readExactly(size, timeout: timeout))
            try Task.checkCancellation()
            let video = try state.accept(packet)
            switch kind {
            case .ready:
                guard let ready = state.ready else { throw NativeFailure.state }
                return .ready(ready)
            case .video:
                guard let video else { throw NativeFailure.state }
                return .video(video)
            case .videoControlStatus: return .videoControl(try VideoControlStatus(packet.payload))
            case .qualityStatus:
                return .quality(fps: Int(packet.payload.readBE(UInt32.self, at: 0)), bitrate: Int(packet.payload.readBE(UInt32.self, at: 4)))
            case .error: return .hostError(try StrictJSON.object(packet.payload, keys: ["code"], limit: 128).string("code"))
            default: return .other
            }
        } catch {
            failed = true
            throw error
        }
    }
}
