// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeApple
import KnotNativeCore
import Security
import Synchronization

/// A viewer that may come back without a number. `secret` proves it each time.
struct MacHostTrustedDevice: Codable, Sendable, Equatable {
    let id: String
    let name: String
    let secret: Data

    func validated() throws -> MacHostTrustedDevice {
        guard try Invitation.base64URL(id).count == 32, secret.count == 32, Invitation.validViewerLabel(name) else {
            throw NativeFailure.malformed
        }
        return self
    }
}

protocol MacHostTrustedDeviceStore: Sendable {
    func load() throws -> [MacHostTrustedDevice]
    func save(_ devices: [MacHostTrustedDevice]) throws
}

/// The registered viewers of one sharing run. It reads the store once, when the
/// user starts sharing, and writes on every change: a viewer that reconnects in
/// the background must never be able to raise a Keychain dialog.
final class MacHostTrustedDevices: Sendable {
    static let maximumDevices = 16
    private let store: any MacHostTrustedDeviceStore
    private let devices: Mutex<[MacHostTrustedDevice]>

    init(store: any MacHostTrustedDeviceStore) throws {
        let loaded = try store.load().map { try $0.validated() }
        guard loaded.count <= Self.maximumDevices, Set(loaded.map(\.id)).count == loaded.count else { throw NativeFailure.malformed }
        self.store = store; devices = Mutex(loaded)
    }

    var count: Int { devices.withLock { $0.count } }
    func device(_ id: String) -> MacHostTrustedDevice? { devices.withLock { $0.first { $0.id == id } } }

    /// Replaces an entry with the same id. Throws `.busy` when the list is full.
    func add(_ device: MacHostTrustedDevice) throws {
        let device = try device.validated()
        try update { list in
            list.removeAll { $0.id == device.id }
            guard list.count < Self.maximumDevices else { throw HostErrorCode.busy }
            list.append(device)
        }
    }
    func remove(_ id: String) throws { try update { $0.removeAll { $0.id == id } } }

    /// Memory changes only once the store has accepted the new list.
    private func update(_ change: (inout [MacHostTrustedDevice]) throws -> Void) throws {
        try devices.withLock { current in
            var next = current
            try change(&next)
            guard next != current else { return }
            try store.save(next)
            current = next
        }
    }
}

/// The host's own Keychain namespace, next to the viewer's and never shared with
/// it. Construction reads nothing.
struct MacHostKeychain: MacHostTrustedDeviceStore {
    static let service = "io.knot.native-preview.mac-host.file.v1"
    static let maximumBytes = 32_768
    private enum Account: String { case identity, devices }

    private let makeAccess: @Sendable () -> any NativeDeviceKeychainAccess
    init(makeAccess: @escaping @Sendable () -> any NativeDeviceKeychainAccess = { SystemNativeDeviceKeychainAccess() }) {
        self.makeAccess = makeAccess
    }

    /// Call only for a user who just asked to share: macOS may ask that user to
    /// authorize an updated app signature, and this blocks until they answer.
    ///
    /// An expired certificate is replaced, because no viewer accepts it any more.
    /// Registered viewers pinned the old one, so they are removed along with it.
    func prepareIdentity(now: Date = Date()) throws -> (identity: MacHostIdentity, isReplacement: Bool) {
        let stored = try read(.identity).map { try MacHostIdentity(encoded: $0) }
        if let stored, !stored.needsRenewal(now: now) {
            guard stored.satisfiesViewerPolicy() else { throw NativeFailure.certificatePolicy }
            return (stored, false)
        }
        let fresh = try MacHostIdentity.make(now: now)
        guard fresh.satisfiesViewerPolicy() else { throw NativeFailure.certificatePolicy }
        try write(.devices, JSONEncoder().encode([MacHostTrustedDevice]()), allowUserInteraction: true)
        try write(.identity, fresh.encoded(), allowUserInteraction: true)
        return (fresh, stored != nil)
    }

    func load() throws -> [MacHostTrustedDevice] {
        try read(.devices).map { try JSONDecoder().decode([MacHostTrustedDevice].self, from: $0) } ?? []
    }
    func save(_ devices: [MacHostTrustedDevice]) throws {
        try write(.devices, JSONEncoder().encode(devices), allowUserInteraction: false)
    }

    private func query(_ account: Account) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
         kSecAttrAccount as String: account.rawValue, kSecUseDataProtectionKeychain as String: false]
    }

    private func read(_ account: Account) throws -> Data? {
        let access = makeAccess()
        return try NativeDeviceKeychainStore(access: access).scopedAccess(allowUserInteraction: true) {
            var request = query(account)
            request[kSecReturnData as String] = true
            request[kSecMatchLimit as String] = kSecMatchLimitOne
            let (status, result) = access.copyMatching(request)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess else { throw NativeDeviceKeychainFailure(operation: .read, status: status) }
            guard let bytes = result as? Data, bytes.count <= Self.maximumBytes else { throw NativeFailure.malformed }
            return bytes
        }
    }

    private func write(_ account: Account, _ bytes: Data, allowUserInteraction: Bool) throws {
        guard bytes.count <= Self.maximumBytes else { throw NativeFailure.oversized }
        let access = makeAccess()
        try NativeDeviceKeychainStore(access: access).scopedAccess(allowUserInteraction: allowUserInteraction) {
            let updated = access.update(query(account), attributes: [kSecValueData as String: bytes])
            if updated == errSecSuccess { return }
            guard updated == errSecItemNotFound else { throw NativeDeviceKeychainFailure(operation: .update, status: updated) }
            var item = query(account)
            item[kSecValueData as String] = bytes
            let added = access.add(item)
            guard added == errSecSuccess else { throw NativeDeviceKeychainFailure(operation: .add, status: added) }
        }
    }
}
