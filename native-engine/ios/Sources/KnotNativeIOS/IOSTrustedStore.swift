// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import KnotNativeCore
import Security

/// A computer this device may reconnect to without a person at the other end.
struct IOSSavedHost: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    /// The route that worked last comes first. At most four, all private or Tailscale.
    let addresses: [String]
    let certificateSHA256: String
    fileprivate let secret: Data

    init(id: String, name: String, addresses: [String], certificateSHA256: String, secret: Data) throws {
        self.id = id; self.name = name; self.addresses = addresses
        self.certificateSHA256 = certificateSHA256; self.secret = secret
        try validate()
    }
    /// A new identity for the host of an authenticated invitation.
    init(invitation: Invitation, name: String) throws {
        try self.init(id: Invitation.encodeBase64URL(Self.random()), name: name, addresses: [invitation.address],
                      certificateSHA256: invitation.certificateSHA256, secret: Self.random())
    }
    var address: String { addresses[0] }

    /// Same credential, with the route that just authenticated moved to the front.
    func reached(at address: String) throws -> IOSSavedHost {
        try IOSSavedHost(id: id, name: name, addresses: EndpointRoutePlanner.recordAuthenticated(newPrimary: address, existing: addresses),
                         certificateSHA256: certificateSHA256, secret: secret)
    }
    func validate() throws {
        guard try Invitation.base64URL(id).count == 32, Invitation.validViewerLabel(name), let first = addresses.first,
              try EndpointRoutePlanner.normalize(primary: first, recent: Array(addresses.dropFirst())) == addresses,
              certificateSHA256.utf8.count == 64,
              certificateSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              secret.count == 32 else { throw NativeFailure.malformed }
    }
    private static func random() throws -> Data {
        var bytes = Data(count: 32)
        guard bytes.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess else {
            throw NativeFailure.trust
        }
        return bytes
    }
}

/// Carries no secret, so it may be shown and logged.
struct IOSKeychainFailure: Error, Equatable, Sendable {
    enum Operation: String, Sendable { case read, add, update }
    let operation: Operation
    let status: OSStatus
}

/// Nothing touches the Keychain until a store method is called.
protocol IOSKeychainAccess: Sendable {
    func copy(_ query: [String: Any]) -> (OSStatus, Data?)
    func add(_ attributes: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus
}

struct IOSSystemKeychain: IOSKeychainAccess {
    func copy(_ query: [String: Any]) -> (OSStatus, Data?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }
    func add(_ attributes: [String: Any]) -> OSStatus { SecItemAdd(attributes as CFDictionary, nil) }
    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }
}

/// One Data Protection item that never leaves this device and never syncs. It opens
/// after the first unlock, so coming back from the lock screen can reconnect.
struct IOSTrustedStore: Sendable {
    static let service = "io.knot.native-ios.trusted-hosts.v1"
    static let maximumHosts = 16
    private static let maximumBytes = 32_768
    private let access: any IOSKeychainAccess
    init(access: any IOSKeychainAccess = IOSSystemKeychain()) { self.access = access }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
         kSecAttrAccount as String: "hosts", kSecUseDataProtectionKeychain as String: true]
    }

    func load() throws -> [IOSSavedHost] { try stored() ?? [] }

    /// Reads first: an item that cannot be read or parsed is never overwritten.
    func save(_ hosts: [IOSSavedHost]) throws {
        guard hosts.count <= Self.maximumHosts, Set(hosts.map(\.id)).count == hosts.count else { throw NativeFailure.oversized }
        for host in hosts { try host.validate() }
        let bytes = try JSONEncoder().encode(hosts)
        guard bytes.count <= Self.maximumBytes else { throw NativeFailure.oversized }
        let value: [String: Any] = [kSecValueData as String: bytes,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        if try stored() == nil {
            let status = access.add(query.merging(value) { $1 })
            guard status == errSecSuccess else { throw IOSKeychainFailure(operation: .add, status: status) }
        } else {
            let status = access.update(query, value)
            guard status == errSecSuccess else { throw IOSKeychainFailure(operation: .update, status: status) }
        }
    }
    /// Adds the host, or replaces the one with the same identity in place.
    @discardableResult func upsert(_ host: IOSSavedHost) throws -> [IOSSavedHost] {
        var hosts = try load()
        if let index = hosts.firstIndex(where: { $0.id == host.id }) { hosts[index] = host } else { hosts.append(host) }
        try save(hosts)
        return hosts
    }
    @discardableResult func remove(_ id: String) throws -> [IOSSavedHost] {
        let hosts = try load().filter { $0.id != id }
        try save(hosts)
        return hosts
    }

    private func stored() throws -> [IOSSavedHost]? {
        let (status, data) = access.copy(query.merging([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]) { $1 })
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw IOSKeychainFailure(operation: .read, status: status) }
        guard let data, data.count <= Self.maximumBytes else { throw NativeFailure.malformed }
        let hosts = try JSONDecoder().decode([IOSSavedHost].self, from: data)
        guard hosts.count <= Self.maximumHosts, Set(hosts.map(\.id)).count == hosts.count else { throw NativeFailure.malformed }
        for host in hosts { try host.validate() }
        return hosts
    }
}

/// Proves a saved secret on the pinned trusted port and gets a one-use invitation.
struct IOSTrustedClient: Sendable {
    static let port: UInt16 = 48635
    typealias ChannelFactory = @Sendable (_ address: String, _ pin: String) throws -> any IOSNativeChannel
    static let pinnedChannel: ChannelFactory = { try IOSPinnedTLSChannel(address: $0, port: port, pin: $1) }

    let host: IOSSavedHost
    let viewerName: String
    private let makeChannel: ChannelFactory

    init(host: IOSSavedHost, viewerName: String, makeChannel: @escaping ChannelFactory = Self.pinnedChannel) throws {
        guard Invitation.validViewerLabel(viewerName) else { throw NativeFailure.malformed }
        try host.validate()
        self.host = host; self.viewerName = viewerName; self.makeChannel = makeChannel
    }

    /// Tries each saved route in turn. Only an unreachable address moves on to the
    /// next one: a wrong certificate or a refused proof ends the attempt at once.
    /// Returns the host with the working route first.
    func connect() async throws -> (host: IOSSavedHost, invitation: Invitation) {
        let routes = EndpointRoutePlanner.probeCandidates(primary: host.address, recent: host.addresses)
        for (index, address) in routes.enumerated() {
            try Task.checkCancellation()
            do {
                let text = try await prove("connect", at: address, answer: "invitation").string("invitation")
                let invitation = try Invitation(text)
                guard invitation.address == address, invitation.certificateSHA256 == host.certificateSHA256 else { throw NativeFailure.trust }
                return (try host.reached(at: address), invitation)
            } catch NativeFailure.transport where index + 1 < routes.count { continue }
        }
        throw NativeFailure.transport
    }

    /// Asks the host to forget this device.
    func revoke() async throws {
        guard try await prove("revoke", at: host.address, answer: "ok").boolean("ok") else { throw NativeFailure.trust }
    }

    /// Hosts accept this only from a viewer that came in with an 8-digit number.
    func register(token: String) async throws {
        let answer = try await exchange(at: host.address) { channel in
            try await send(["op": "register", "id": host.id, "name": viewerName, "value": token,
                            "key": Invitation.encodeBase64URL(host.secret)], on: channel)
            return try await receive("ok", on: channel)
        }
        guard try answer.boolean("ok") else { throw NativeFailure.trust }
    }

    static func transcript(operation: String, hostID: String, nonce: String, viewerName: String, pin: String) -> Data {
        Data("KnotNativeTrusted:v1\n\(operation)\n\(hostID)\n\(nonce)\n\(viewerName)\n\(pin)".utf8)
    }

    private func prove(_ operation: String, at address: String, answer key: String) async throws -> [String: JSONValue] {
        try await exchange(at: address) { channel in
            try await send(["op": operation, "id": host.id, "name": viewerName, "value": "", "key": ""], on: channel)
            let nonce = try await receive("nonce", on: channel).string("nonce")
            guard try Invitation.base64URL(nonce).count == 32 else { throw NativeFailure.malformed }
            let proof = HMAC<SHA256>.authenticationCode(
                for: Self.transcript(operation: operation, hostID: host.id, nonce: nonce, viewerName: viewerName, pin: host.certificateSHA256),
                using: SymmetricKey(data: host.secret))
            try await send(["proof": Invitation.encodeBase64URL(Data(proof))], on: channel)
            return try await receive(key, on: channel)
        }
    }
    private func exchange(at address: String, _ body: (any IOSNativeChannel) async throws -> [String: JSONValue]) async throws -> [String: JSONValue] {
        let channel = try makeChannel(address, host.certificateSHA256)
        return try await withTaskCancellationHandler {
            defer { channel.close() }
            try await channel.start()
            return try await body(channel)
        } onCancel: { channel.close() }
    }
    private func send(_ fields: [String: String], on channel: any IOSNativeChannel) async throws {
        try await channel.send(Packet(kind: .hello, payload: JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])))
    }
    private func receive(_ key: String, on channel: any IOSNativeChannel) async throws -> [String: JSONValue] {
        let header = try await channel.readExactly(5, timeout: .seconds(10))
        let length = Int(header.readBE(UInt32.self, at: 1)), isError = header.first == Kind.error.rawValue
        guard isError || header.first == Kind.hello.rawValue, (1...(isError ? 128 : 4096)).contains(length) else { throw NativeFailure.malformed }
        let payload = try await channel.readExactly(length, timeout: .seconds(10))
        guard isError else { return try StrictJSON.object(payload, keys: [key], limit: 4096) }
        switch try StrictJSON.object(payload, keys: ["code"], limit: 128).string("code") {
        case "rejected": throw NativeFailure.trust
        case "busy": throw NativeFailure.transport // Locked, or serving someone else. Worth another try.
        default: throw NativeFailure.malformed
        }
    }
}
