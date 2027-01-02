// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// The closed set of codes a host may put on the wire. It is also the error type
/// for everything a host rejects from a viewer, so a caller can only ever send
/// an authored code. Mirrors `ProtocolException.Code` in the Windows host.
public enum HostErrorCode: String, Error, Sendable, Equatable, CaseIterable {
    case auth, expired, declined, busy, capture, encoder, input
    case `protocol`, timeout, closed
}

public enum HostErrorPacket {
    public static func packet(_ code: HostErrorCode) -> Packet {
        Packet(kind: .error, payload: Data("{\"code\":\"\(code.rawValue)\"}".utf8))
    }
    /// Fails closed on any string outside the authored set.
    public static func packet(code: String) throws -> Packet {
        guard let known = HostErrorCode(rawValue: code) else { throw NativeFailure.malformed }
        return packet(known)
    }
}

/// A viewer's first message. Parsing never authenticates: the token still has to
/// win a single-use claim in `HostSessionStateMachine`.
public struct HostHello: Sendable, Equatable {
    public static let maximumBytes = 4096
    public static let tokenBytes = 32

    public let token: Data
    public let name: String
    public let wantsFiles: Bool
    public let wantsVideoControl: Bool
    public let wantsCapabilities: Bool

    /// Throws `.auth` for a malformed token and `.protocol` for everything else.
    public init(_ payload: Data) throws(HostErrorCode) {
        let encodedToken: String
        do {
            let json = try StrictJSON.object(
                payload,
                required: ["v", "token", "name"],
                optional: ["filesVersion", "videoControlVersion", "capabilitiesVersion"],
                limit: Self.maximumBytes
            )
            func optIn(_ key: String, version: Int) throws -> Bool {
                guard json[key] != nil else { return false }
                guard try json.integer(key) == version else { throw NativeFailure.unsupported }
                return true
            }
            wantsFiles = try optIn("filesVersion", version: 2)
            wantsVideoControl = try optIn("videoControlVersion", version: 1)
            wantsCapabilities = try optIn("capabilitiesVersion", version: HostCapabilities.wireVersion)
            guard try json.integer("v") == 1 else { throw NativeFailure.unsupported }
            name = try json.string("name")
            guard Invitation.validViewerLabel(name) else { throw NativeFailure.malformed }
            encodedToken = try json.string("token")
        } catch { throw HostErrorCode.protocol }
        guard encodedToken.utf8.count == 43, let decoded = try? Invitation.base64URL(encodedToken),
              decoded.count == Self.tokenBytes else { throw HostErrorCode.auth }
        token = decoded
    }
}

/// The host's one-use startup offer. Extensions the viewer did not ask for are
/// left out, because an older or stricter viewer closes on an unsolicited one.
public struct HostReadyOffer: Sendable, Equatable {
    public let video: VideoConfiguration
    public let capabilities: HostCapabilities?
    public let files: NativeFileOffer?
    public let clipboard: Bool
    public let quality: Bool
    public let trusted: Bool
    public let videoControl: Bool

    /// What this engine implements today: H.264 video and absolute pointer input.
    public static func macOSCapabilities() throws -> HostCapabilities {
        try HostCapabilities(hostOS: .macos, codecs: [.h264], pointerModes: [.absolute])
    }

    public init(
        video: VideoConfiguration,
        for hello: HostHello,
        capabilities: HostCapabilities? = nil,
        files: NativeFileOffer? = nil,
        clipboard: Bool = false,
        quality: Bool = false,
        trusted: Bool = false,
        videoControl: Bool = false
    ) throws {
        guard video.isValid else { throw NativeFailure.malformed }
        let offered = try capabilities ?? Self.macOSCapabilities()
        guard offered.hostOS == .macos else { throw NativeFailure.malformed }
        // Ready requires quality alongside video control; a host offering only
        // one of them is misconfigured regardless of what the viewer asked for.
        guard !videoControl || quality else { throw NativeFailure.malformed }
        self.video = video
        self.capabilities = hello.wantsCapabilities ? offered : nil
        self.files = hello.wantsFiles ? files : nil
        self.clipboard = clipboard
        self.quality = quality
        self.trusted = trusted
        self.videoControl = videoControl && hello.wantsVideoControl
    }

    public func packet() throws -> Packet {
        var fields: [String: Any] = [
            "v": 1, "codec": "h264-annexb", "width": video.width, "height": video.height,
            "fps": video.fps, "bitrate": video.bitrate, "hardwareEncoder": true
        ]
        if let capabilities {
            fields["capabilitiesVersion"] = capabilities.version
            fields["hostOS"] = capabilities.hostOS.rawValue
            fields["hostCodecs"] = capabilities.encodedCodecs
            fields["pointerModes"] = capabilities.encodedPointerModes
        }
        if let files {
            fields["filesVersion"] = 2
            fields["filePort"] = Int(files.port)
            fields["fileToken"] = files.token
            fields["fileRootName"] = files.rootName
        }
        if clipboard { fields["clipboardVersion"] = 1 }
        if quality { fields["qualityVersion"] = 1 }
        if trusted { fields["trustedVersion"] = 1 }
        if videoControl { fields["videoControlVersion"] = 1 }
        let payload = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        // The viewer's own parser is the contract, so never emit what it rejects.
        _ = try Ready(payload)
        return Packet(kind: .ready, payload: payload)
    }
}

/// One Annex-B access unit that already passed the viewer's parser.
public struct HostEncodedFrame: Sendable, Equatable {
    public let annexB: Data
    public let isIDR: Bool

    public init(annexB: Data) throws {
        let unit = try AccessUnit(annexB: annexB)
        try self.init(annexB: annexB, unit: unit)
    }

    fileprivate init(annexB: Data, unit: AccessUnit) throws {
        // A viewer can only start decoding at an IDR that carries its own sets.
        guard !unit.isIDR || (!unit.sps.isEmpty && !unit.pps.isEmpty) else { throw NativeFailure.malformed }
        self.annexB = annexB; isIDR = unit.isIDR
    }
}

/// Turns encoder output into wire `.video` packets and owns their sequence.
public struct HostVideoFrameBuilder: Sendable {
    public static let headerBytes = 17
    public static let maximumFrameBytes = 4_194_304 - headerBytes

    public private(set) var sequence: UInt64 = 0
    public init() {}

    public mutating func packet(_ frame: HostEncodedFrame, captureMicroseconds: UInt64) throws -> Packet {
        guard sequence < UInt64.max else { throw NativeFailure.state }
        sequence += 1
        var payload = Data(capacity: Self.headerBytes + frame.annexB.count)
        payload.appendBE(sequence)
        payload.appendBE(captureMicroseconds)
        payload.append(frame.isIDR ? 1 : 0)
        payload.append(frame.annexB)
        return Packet(kind: .video, payload: payload)
    }

    /// Converts length-prefixed NAL units to Annex B. Parameter sets are placed
    /// in front of an IDR only, and only when the sample does not carry its own.
    public static func frame(avcc: Data, lengthBytes: Int = 4, sps: [Data], pps: [Data]) throws -> HostEncodedFrame {
        guard [1, 2, 4].contains(lengthBytes), !avcc.isEmpty else { throw NativeFailure.malformed }
        guard avcc.count <= maximumFrameBytes else { throw NativeFailure.oversized }
        var nals: [Data] = []
        var cursor = avcc.startIndex
        while cursor < avcc.endIndex {
            guard avcc.endIndex - cursor > lengthBytes, nals.count < 128 else { throw NativeFailure.malformed }
            let size = avcc[cursor..<(cursor + lengthBytes)].reduce(0) { $0 << 8 | Int($1) }
            cursor += lengthBytes
            guard size > 0, size <= avcc.endIndex - cursor else { throw NativeFailure.malformed }
            nals.append(avcc[cursor..<(cursor + size)])
            cursor += size
        }
        func has(_ type: UInt8) -> Bool { nals.contains { $0.first.map { $0 & 31 == type } ?? false } }
        if has(5) {
            let missing = (has(7) ? [] : sps) + (has(8) ? [] : pps)
            guard missing.allSatisfy({ !$0.isEmpty }) else { throw NativeFailure.malformed }
            nals.insert(contentsOf: missing, at: 0)
        }
        var annexB = Data(capacity: nals.reduce(0) { $0 + 4 + $1.count })
        for nal in nals { annexB.append(contentsOf: [0, 0, 0, 1]); annexB.append(nal) }
        let unit = try AccessUnit(annexB: annexB)
        // A start code inside a NAL would reach the viewer as a different unit.
        guard unit.nals.count == nals.count else { throw NativeFailure.malformed }
        return try HostEncodedFrame(annexB: annexB, unit: unit)
    }
}

public enum HostMouseButton: UInt8, Sendable, Equatable, CaseIterable { case left = 1, right = 2, middle = 3 }

public enum HostPointerAction: Sendable, Equatable {
    case move, down(HostMouseButton), up(HostMouseButton)
    init?(wire: UInt8) {
        if wire == 0 { self = .move; return }
        guard let button = HostMouseButton(rawValue: (wire + 1) / 2) else { return nil }
        self = wire % 2 == 1 ? .down(button) : .up(button)
    }
}

public extension Packet {
    static let maximumClientInputBytes = 1024

    /// The host's counterpart of `serverHeader`: bounds a viewer's packet before
    /// anything is allocated for it. Hello comes first and only once.
    static func clientHeader(_ bytes: Data, expectsHello: Bool) throws(HostErrorCode) -> (kind: Kind, size: Int) {
        guard bytes.count == 5, let kind = Kind(rawValue: bytes.readBE(UInt8.self, at: 0)) else { throw .protocol }
        let size = Int(bytes.readBE(UInt32.self, at: 1))
        switch kind {
        case .hello where expectsHello: guard (1...HostHello.maximumBytes).contains(size) else { throw .protocol }
        case .key, .text, .pointer, .wheel, .releaseAll, .heartbeat:
            guard !expectsHello, size <= maximumClientInputBytes else { throw .protocol }
        default: throw .protocol
        }
        return (kind, size)
    }
}

/// Viewer packets admitted per second. A delivery burst after a network stall
/// passes; sustained abuse does not. Same budget as the Windows host.
public struct HostInputRateLimiter: Sendable {
    public static let perSecond = 500.0, burst = 1000.0
    private var tokens = HostInputRateLimiter.burst
    private var last: ContinuousClock.Instant?
    public init() {}
    public mutating func admit(now: ContinuousClock.Instant) -> Bool {
        if let last, now > last { tokens = min(Self.burst, tokens + (now - last) / .seconds(1) * Self.perSecond) }
        last = max(last ?? now, now)
        guard tokens >= 1 else { return false }
        tokens -= 1
        return true
    }
}

/// Viewer input after the handshake, validated to the same bounds as `Input`.
public enum HostClientPacket: Sendable, Equatable {
    case key(scan: UInt16, extended: Bool, down: Bool)
    case text(String)
    case pointer(HostPointerAction, x: UInt16, y: UInt16)
    case wheel(vertical: Int32, horizontal: Int32)
    case releaseAll
    case heartbeat

    public init(_ packet: Packet) throws(HostErrorCode) {
        let bytes = packet.payload
        switch packet.kind {
        case .key:
            guard bytes.count == 4, bytes.readBE(UInt8.self, at: 0) <= 1, bytes.readBE(UInt8.self, at: 3) <= 1,
                  (1...255).contains(bytes.readBE(UInt16.self, at: 1)) else { throw .protocol }
            self = .key(scan: bytes.readBE(UInt16.self, at: 1), extended: bytes.readBE(UInt8.self, at: 3) == 1,
                        down: bytes.readBE(UInt8.self, at: 0) == 1)
        case .text:
            guard (1...1024).contains(bytes.count), let text = String(validating: bytes, as: UTF8.self),
                  text.utf16.count <= 512, !text.utf8.contains(0) else { throw .protocol }
            self = .text(text)
        case .pointer:
            guard bytes.count == 5, let action = HostPointerAction(wire: bytes.readBE(UInt8.self, at: 0)) else { throw .protocol }
            self = .pointer(action, x: bytes.readBE(UInt16.self, at: 1), y: bytes.readBE(UInt16.self, at: 3))
        case .wheel:
            guard bytes.count == 8 else { throw .protocol }
            let vertical = bytes.readBE(Int32.self, at: 0), horizontal = bytes.readBE(Int32.self, at: 4)
            guard (-1200...1200).contains(vertical), (-1200...1200).contains(horizontal) else { throw .protocol }
            self = .wheel(vertical: vertical, horizontal: horizontal)
        case .releaseAll:
            guard bytes.isEmpty else { throw .protocol }
            self = .releaseAll
        case .heartbeat:
            guard bytes.isEmpty else { throw .protocol }
            self = .heartbeat
        default: throw .protocol
        }
    }
}
