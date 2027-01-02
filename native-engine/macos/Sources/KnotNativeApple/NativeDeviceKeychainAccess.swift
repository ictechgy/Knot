// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Security

/// Contains only non-secret error metadata suitable for diagnostics.
public struct NativeDeviceKeychainFailure: Error, Equatable, Sendable {
    public enum Operation: String, Sendable {
        case read, update, add, prepareReadback, interactionState, interactionPolicy, restoreInteractionPolicy
    }
    public let operation: Operation
    public let status: OSStatus
    public init(operation: Operation, status: OSStatus) { self.operation = operation; self.status = status }
}

/// The seam never touches the OS until a store operation is explicitly called.
public protocol NativeDeviceKeychainAccess {
    func copyMatching(_ query: [String: Any]) -> (OSStatus, CFTypeRef?)
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func add(_ attributes: [String: Any]) -> OSStatus
    func interactionAllowed() -> (OSStatus, Bool)
    func setInteractionAllowed(_ allowed: Bool) -> OSStatus
}

public struct SystemNativeDeviceKeychainAccess: NativeDeviceKeychainAccess {
    public init() {}
    public func copyMatching(_ query: [String: Any]) -> (OSStatus, CFTypeRef?) {
        var result: CFTypeRef?
        return (SecItemCopyMatching(query as CFDictionary, &result), result)
    }
    public func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }
    public func add(_ attributes: [String: Any]) -> OSStatus { SecItemAdd(attributes as CFDictionary, nil) }
    // LAContext.interactionNotAllowed does not suppress file-based Keychain ACL
    // prompts. Use the legacy process-local policy for a serialized sync scope.
    public func interactionAllowed() -> (OSStatus, Bool) {
        var allowed: DarwinBoolean = false
        let status = SecKeychainGetUserInteractionAllowed(&allowed)
        return (status, allowed.boolValue)
    }
    public func setInteractionAllowed(_ allowed: Bool) -> OSStatus {
        SecKeychainSetUserInteractionAllowed(allowed)
    }
}

/// Runs one serialized Keychain operation under an explicit interaction policy. Each
/// side adds its own items: the viewer in an extension, the host in `MacHostKeychain`.
public struct NativeDeviceKeychainStore {
    private static let accessLock = NSLock()
    public let access: any NativeDeviceKeychainAccess
    public init(access: any NativeDeviceKeychainAccess) { self.access = access }

    /// One lock for every namespace: the interaction policy is process-wide.
    public func scopedAccess<T>(allowUserInteraction: Bool, _ action: () throws -> T) throws -> T {
        if allowUserInteraction {
            Self.accessLock.lock()
        } else if !Self.accessLock.try() {
            // A foreground authorization dialog may own the process policy.
            // Background/main-actor callers must fail promptly rather than wait.
            throw NativeDeviceKeychainFailure(operation: .interactionPolicy, status: errSecInteractionNotAllowed)
        }
        defer { Self.accessLock.unlock() }
        let (status, previous) = access.interactionAllowed()
        guard status == errSecSuccess else {
            throw NativeDeviceKeychainFailure(operation: .interactionState, status: status)
        }
        let changed = access.setInteractionAllowed(allowUserInteraction)
        guard changed == errSecSuccess else {
            let restored = access.setInteractionAllowed(previous)
            guard restored == errSecSuccess else {
                throw NativeDeviceKeychainFailure(operation: .restoreInteractionPolicy, status: restored)
            }
            throw NativeDeviceKeychainFailure(operation: .interactionPolicy, status: changed)
        }
        let result = Result(catching: action)
        let restored = access.setInteractionAllowed(previous)
        guard restored == errSecSuccess else {
            throw NativeDeviceKeychainFailure(operation: .restoreInteractionPolicy, status: restored)
        }
        return try result.get()
    }
}
