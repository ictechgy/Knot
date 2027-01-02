// SPDX-License-Identifier: GPL-3.0-only
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import KnotNativeCore
import SystemConfiguration

public struct MacHostPermissions: Sendable, Equatable {
    public var screenRecording: Bool, accessibility: Bool
    var isComplete: Bool { screenRecording && accessibility }
}

/// Everything `MacHostModel` needs from macOS. Nothing in it runs until the user
/// starts sharing, and tests replace all of it.
struct MacHostEnvironment: Sendable {
    struct Prepared: Sendable {
        let sharing: any MacHostSharing
        /// The certificate had expired, so registered viewers have to enroll again.
        let hasNewIdentity: Bool
    }
    var permissions: @Sendable () -> MacHostPermissions
    /// Lets macOS ask for whatever is missing.
    var requestPermissions: @Sendable (MacHostPermissions) -> Void
    var addresses: @Sendable () -> [String]
    var prepare: @Sendable (@escaping @Sendable (MacHostSharingEvent) -> Void) async throws -> Prepared

    static let live = MacHostEnvironment(
        permissions: { MacHostPermissions(screenRecording: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted()) },
        requestPermissions: { current in
            if !current.screenRecording { CGRequestScreenCaptureAccess() }
            if !current.accessibility { _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) }
        },
        addresses: privateAddresses,
        prepare: { onEvent in
            // The Keychain may wait for the user, which must not hold up an actor.
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try prepareLive(onEvent) })
                }
            }
        })

    private static func prepareLive(_ onEvent: @escaping @Sendable (MacHostSharingEvent) -> Void) throws -> Prepared {
        let keychain = MacHostKeychain(), power = MacHostPowerMonitor()
        let (identity, isReplacement) = try keychain.prepareIdentity()
        let stack = try MacHostStack(
            identity: identity, devices: MacHostTrustedDevices(store: keychain), hostName: hostName(),
            isLocked: { power.isScreenLocked() },
            makeServer: { sink in
                try MacHostServer(identity: identity.identity, certificateSHA256: identity.certificateSHA256, power: power, onEvent: sink)
            }, onEvent: onEvent)
        return Prepared(sharing: stack, hasNewIdentity: isReplacement)
    }

    /// The name from System Settings, shortened to what the wire can carry.
    static func hostName(_ name: String? = SCDynamicStoreCopyComputerName(nil, nil) as String?) -> String {
        var label = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        while label.utf8.count > 64 { label.removeLast() }
        return Invitation.validViewerLabel(label) ? label : "Mac"
    }

    /// Where a viewer on the same network or tailnet can reach this Mac.
    static func privateAddresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        var found: [(name: String, address: String)] = []
        for entry in sequence(first: head, next: { $0.pointee.ifa_next }) {
            let flags = Int32(bitPattern: entry.pointee.ifa_flags)
            guard let raw = entry.pointee.ifa_addr, raw.pointee.sa_family == sa_family_t(AF_INET),
                  flags & (IFF_UP | IFF_RUNNING) == IFF_UP | IFF_RUNNING, flags & IFF_LOOPBACK == 0 else { continue }
            let octets = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr.s_addr) { Array($0) } }
            let address = octets.map(String.init).joined(separator: ".")
            if Invitation.isPrivateIPv4(address), !found.contains(where: { $0.address == address }) {
                found.append((String(cString: entry.pointee.ifa_name), address))
            }
        }
        // Wi-Fi and Ethernet first; tunnels and bridges after them.
        let physical = found.filter { $0.name.hasPrefix("en") }, other = found.filter { !$0.name.hasPrefix("en") }
        return (physical + other).map(\.address)
    }
}
