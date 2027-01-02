// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import KnotNativeApple
import KnotNativeCore
import Network
import Security

/// Lets a registered viewer come back without a number. Over pinned TLS it proves
/// its secret against a fresh challenge and gets one short-lived media invitation.
///
/// A locked screen never closes this port: viewers are told `busy`, which they
/// retry, whereas a refused connection or a rejection would end their recovery.
final class MacHostTrustedServer: Sendable {
    static let defaultPort: UInt16 = 48635
    static let maximumBytes = 4096

    struct Registration: Sendable {
        let device: MacHostTrustedDevice
        /// The media token this viewer's enrollment gave it.
        let token: Data
        let peerAddress: String
    }
    /// The decisions that are not about the wire. Each may throw a `HostErrorCode`:
    /// `.busy` is passed on, and everything else becomes one flat rejection.
    struct Actions: Sendable {
        /// Stores the device if its enrollment entitles it to be.
        let register: @Sendable (Registration) throws -> Void
        /// Returns a single-use invitation naming `localAddress`.
        let invite: @Sendable (_ device: MacHostTrustedDevice, _ localAddress: String) throws -> String
        let revoke: @Sendable (_ deviceID: String) throws -> Void
    }

    private let listener: MacHostExchangeListener

    init(identity: MacHostIdentity, bindAddress: IPv4Address = .any, port: UInt16 = MacHostTrustedServer.defaultPort,
         allowLoopback: Bool = false, device: @escaping @Sendable (String) -> MacHostTrustedDevice?,
         isLocked: @escaping @Sendable () -> Bool, actions: Actions, onFailure: @escaping @Sendable () -> Void = {}) throws {
        let exchange = Exchange(pin: identity.certificateSHA256, device: device, isLocked: isLocked, actions: actions)
        listener = try MacHostExchangeListener(
            label: "KnotNativePreview.host-trusted", bindAddress: bindAddress, port: port, allowLoopback: allowLoopback,
            identity: identity.identity, onFailure: onFailure, handler: { await exchange.run($0) })
    }

    func start() async throws -> UInt16 { try await listener.start() }
    func stop() { listener.stop() }

    private struct Exchange: Sendable {
        let pin: String
        let device: @Sendable (String) -> MacHostTrustedDevice?
        let isLocked: @Sendable () -> Bool
        let actions: Actions

        func run(_ peer: MacHostExchange) async {
            do {
                let reply = try await answer(peer)
                try await peer.send(Packet(kind: .hello, payload: reply).encoded, isLast: true)
            } catch NativeFailure.transport {
                // Nobody is left to answer.
            } catch is NativeDeviceKeychainFailure {
                // This Mac's own trouble must not read as a verdict on the viewer.
            } catch {
                // An unknown device, a wrong proof and a malformed request look alike.
                let code = error as? HostErrorCode == .busy ? "busy" : "rejected"
                try? await peer.send(Packet(kind: .error, payload: Data("{\"code\":\"\(code)\"}".utf8)).encoded, isLast: true)
            }
        }

        private func answer(_ peer: MacHostExchange) async throws -> Data {
            let request = try await receive(["op", "id", "name", "value", "key"], from: peer)
            let operation = try request.string("op"), id = try request.string("id"), name = try request.string("name")
            let value = try request.string("value"), key = try request.string("key")
            guard Invitation.validViewerLabel(name) else { throw HostErrorCode.protocol }
            switch operation {
            case "register":
                let device = try MacHostTrustedDevice(id: id, name: name, secret: Invitation.base64URL(key)).validated()
                try actions.register(Registration(device: device, token: Invitation.base64URL(value), peerAddress: peer.peerAddress))
                return try json(["ok": true])
            case "connect", "revoke":
                guard value.isEmpty, key.isEmpty, let known = device(id) else { throw HostErrorCode.auth }
                try await challenge(known, operation: operation, name: name, peer: peer)
                // The device may have been removed while it was answering.
                guard device(id) == known else { throw HostErrorCode.auth }
                if operation == "revoke" {
                    try actions.revoke(id)
                    return try json(["ok": true])
                }
                guard !isLocked() else { throw HostErrorCode.busy }
                return try json(["invitation": actions.invite(known, peer.localAddress)])
            default: throw HostErrorCode.protocol
            }
        }

        private func challenge(_ device: MacHostTrustedDevice, operation: String, name: String, peer: MacHostExchange) async throws {
            var bytes = Data(count: 32)
            guard bytes.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess else {
                throw HostErrorCode.busy
            }
            let nonce = Invitation.encodeBase64URL(bytes)
            try await peer.send(Packet(kind: .hello, payload: json(["nonce": nonce])).encoded)
            let proof = try Invitation.base64URL(await receive(["proof"], from: peer).string("proof"))
            let transcript = Data("KnotNativeTrusted:v1\n\(operation)\n\(device.id)\n\(nonce)\n\(name)\n\(pin)".utf8)
            // Compares in constant time.
            guard HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: transcript, using: SymmetricKey(data: device.secret)) else {
                throw HostErrorCode.auth
            }
        }

        private func receive(_ keys: Set<String>, from peer: MacHostExchange) async throws -> [String: JSONValue] {
            let header = try await peer.read(5)
            let length = Int(header.readBE(UInt32.self, at: 1))
            guard header.first == Kind.hello.rawValue, (1...MacHostTrustedServer.maximumBytes).contains(length) else {
                throw HostErrorCode.protocol
            }
            return try StrictJSON.object(await peer.read(length), keys: keys, limit: MacHostTrustedServer.maximumBytes)
        }

        private func json(_ object: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        }
    }
}
