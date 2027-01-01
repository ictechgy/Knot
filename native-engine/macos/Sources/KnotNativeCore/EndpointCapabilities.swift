// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public enum HostOS: String, Sendable, Equatable, CaseIterable {
    case windows
    case macos
}

public enum HostVideoCodec: String, Sendable, Equatable, CaseIterable {
    case h264
    case hevc
}

public enum HostPointerMode: String, Sendable, Equatable, CaseIterable {
    case absolute
    case relative
    case touch
}

/// Backward-compatible scalar-JSON host capability advertisement negotiated via
/// `capabilitiesVersion: 1` in Hello/Ready. Pure Core value type shared across
/// macOS and future iOS/iPadOS targets.
public struct HostCapabilities: Sendable, Equatable {
    public static let wireVersion = 1
    public static let wireKeys: Set<String> = [
        "capabilitiesVersion", "hostOS", "hostCodecs", "pointerModes"
    ]

    public let version: Int
    public let hostOS: HostOS
    public let codecs: [HostVideoCodec]
    public let pointerModes: [HostPointerMode]

    public init(
        version: Int = HostCapabilities.wireVersion,
        hostOS: HostOS,
        codecs: [HostVideoCodec],
        pointerModes: [HostPointerMode]
    ) throws {
        guard version == Self.wireVersion else { throw NativeFailure.unsupported }
        guard !codecs.isEmpty, Set(codecs).count == codecs.count else { throw NativeFailure.malformed }
        guard !pointerModes.isEmpty, Set(pointerModes).count == pointerModes.count else { throw NativeFailure.malformed }
        self.version = version
        self.hostOS = hostOS
        self.codecs = codecs
        self.pointerModes = pointerModes
    }

    public init(json: [String: JSONValue]) throws {
        let ver = try json.integer("capabilitiesVersion")
        guard ver == Self.wireVersion else { throw NativeFailure.unsupported }
        guard let os = HostOS(rawValue: try json.string("hostOS")) else {
            throw NativeFailure.malformed
        }
        let parsedCodecs = try Self.parseTokenList(try json.string("hostCodecs"), as: HostVideoCodec.self)
        let parsedModes = try Self.parseTokenList(try json.string("pointerModes"), as: HostPointerMode.self)
        try self.init(version: ver, hostOS: os, codecs: parsedCodecs, pointerModes: parsedModes)
    }

    public var encodedCodecs: String { codecs.map(\.rawValue).joined(separator: ",") }
    public var encodedPointerModes: String { pointerModes.map(\.rawValue).joined(separator: ",") }

    private static func parseTokenList<T: RawRepresentable & Hashable>(
        _ raw: String,
        as type: T.Type
    ) throws -> [T] where T.RawValue == String {
        guard !raw.isEmpty, raw.utf8.count <= 64 else { throw NativeFailure.malformed }
        let pieces = raw.split(separator: ",", omittingEmptySubsequences: false)
        var values: [T] = []
        var seen: Set<T> = []
        for piece in pieces {
            guard !piece.isEmpty, let parsed = T(rawValue: String(piece)), seen.insert(parsed).inserted else {
                throw NativeFailure.malformed
            }
            values.append(parsed)
        }
        guard !values.isEmpty else { throw NativeFailure.malformed }
        return values
    }
}

/// Bounded private/Tailscale IPv4 route planner for pinned hosts.
/// Never accepts public IPv4s, hostnames, or unbounded address lists.
public enum EndpointRoutePlanner {
    public static let maximumAddresses = 4

    /// Normalizes a primary address plus optional recent addresses into a bounded,
    /// deduplicated list starting with `primary`. Fails closed on any non-private IPv4.
    public static func normalize(primary: String, recent: [String]) throws -> [String] {
        guard Invitation.isPrivateIPv4(primary) else { throw NativeFailure.malformed }
        var ordered: [String] = [primary]
        var seen: Set<String> = [primary]
        for candidate in recent {
            guard Invitation.isPrivateIPv4(candidate) else { throw NativeFailure.malformed }
            if seen.insert(candidate).inserted && ordered.count < maximumAddresses {
                ordered.append(candidate)
            }
        }
        return ordered
    }

    /// Promotes a newly authenticated private IPv4 to primary while retaining up to
    /// `maximumAddresses - 1` distinct previous routes (e.g. Wi-Fi + Tailscale).
    public static func recordAuthenticated(newPrimary: String, existing: [String]) throws -> [String] {
        try normalize(primary: newPrimary, recent: existing)
    }

    /// Produces the ordered probe list for reconnection: an in-memory verified route
    /// (if valid and distinct) comes first, followed by the stored primary and recent routes.
    public static func probeCandidates(
        primary: String,
        recent: [String],
        memoryOverride: String? = nil
    ) -> [String] {
        var ordered: [String] = []
        var seen: Set<String> = []
        func appendIfValid(_ value: String?) {
            guard let value, Invitation.isPrivateIPv4(value),
                  seen.insert(value).inserted, ordered.count < maximumAddresses else { return }
            ordered.append(value)
        }
        appendIfValid(memoryOverride)
        appendIfValid(primary)
        for item in recent { appendIfValid(item) }
        return ordered
    }
}
