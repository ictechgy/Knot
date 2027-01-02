// SPDX-License-Identifier: GPL-3.0-only
import CoreGraphics
import CoreVideo
import CryptoKit
import Foundation
import KnotNativeApple
import KnotNativeCore
import Network
import Security
import Testing
import VideoToolbox
@testable import KnotNativeHost
@testable import KnotNativePreview

// The shipping viewer talks to the real server over real loopback TLS. Capture,
// encoder, input and power are stand-ins: no live screen, event, Keychain or sleep state.

/// A fresh certificate, imported into memory only.
private final class HostIdentity: @unchecked Sendable {
    static let shared = Result { try HostIdentity() }
    let identity: SecIdentity
    let pin: String
    private init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("knot-mac-host-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        func path(_ name: String) -> String { directory.appendingPathComponent(name).path }
        func openssl(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = arguments; process.environment = ["PATH": "/usr/bin:/bin"]
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw NativeFailure.trust }
        }
        try Data("[req]\ndistinguished_name=dn\nprompt=no\n[dn]\nCN=knot-native\n".utf8).write(to: URL(fileURLWithPath: path("c.cnf")))
        try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "1", "-config", path("c.cnf"),
                     "-keyout", path("k.pem"), "-out", path("c.pem"), "-addext", "subjectAltName=DNS:knot-native",
                     "-addext", "extendedKeyUsage=serverAuth", "-addext", "basicConstraints=critical,CA:FALSE"])
        try openssl(["pkcs12", "-export", "-inkey", path("k.pem"), "-in", path("c.pem"), "-out", path("i.p12"), "-passout", "pass:test-only"])
        var imported: CFArray?
        let options = [kSecImportExportPassphrase: "test-only", kSecImportToMemoryOnly: true] as CFDictionary
        guard SecPKCS12Import(try Data(contentsOf: URL(fileURLWithPath: path("i.p12"))) as CFData, options, &imported) == errSecSuccess,
              let value = (imported as? [[String: Any]])?.first?[kSecImportItemIdentity as String] else { throw NativeFailure.trust }
        identity = value as! SecIdentity
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else { throw NativeFailure.trust }
        pin = SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02x", $0) }.joined()
    }
}

private final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func update(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}

private let profile = VideoConfiguration(width: 320, height: 240, fps: 30, bitrate: 1_000_000)

private final class FakeCapture: MacHostFrameCapturing {
    typealias Handlers = (frame: @Sendable (MacHostCapturedFrame) -> Void, end: @Sendable () -> Void)
    let handlers = Box<Handlers?>(nil), stopped = Box(false)
    let early: MacHostCapturedFrame?
    init(early: MacHostCapturedFrame? = nil) { self.early = early }
    func start(_ video: VideoConfiguration, onFrame: @escaping @Sendable (MacHostCapturedFrame) -> Void,
               onEnd: @escaping @Sendable () -> Void) async throws(HostErrorCode) -> MacHostCaptureSource {
        handlers.update { $0 = (onFrame, onEnd) }
        if let early { onFrame(early) }
        guard let bounds = try? HostDisplayBounds(x: 0, y: 0, width: 1000, height: 1000) else { throw .capture }
        return MacHostCaptureSource(video: video, bounds: bounds)
    }
    func stop() { stopped.update { $0 = true } }
}

/// Answers each picture with fixed NAL units: an IDR first, then predicted frames.
private final class FakeEncoder: MacHostVideoEncoding {
    typealias Handler = @Sendable (Result<MacHostEncodedSample, NativeFailure>) -> Void
    let handler = Box<Handler?>(nil), encoded = Box(0), drops = Box(0), stopped = Box(false)
    func start(_ video: VideoConfiguration, onSample: @escaping Handler) throws { handler.update { $0 = onSample } }
    func encode(_ pixels: CVPixelBuffer, captureMicroseconds: UInt64, forceIDR: Bool) throws {
        if drops.value > 0 { drops.update { $0 -= 1 }; return } // a dropped frame reports nothing
        let sets = encoded.value == 0
        encoded.update { $0 += 1 }
        let nals: [[UInt8]] = sets ? [[0x67, 0x64, 0, 0x1f], [0x68, 0xee, 0x3c], [0x65, 0x88, 0x84]] : [[0x41, 0x9a, 0x02]]
        let frame = try HostEncodedFrame(annexB: Data(nals.flatMap { [0, 0, 0, 1] + $0 }))
        handler.value?(.success(MacHostEncodedSample(frame: frame, captureMicroseconds: captureMicroseconds)))
    }
    func drain() throws {}
    func stop() { stopped.update { $0 = true } }
}

/// The real encoder in software, because CI machines have no hardware one. Unlike
/// low-latency hardware it holds pictures back, so each one is flushed.
private final class SoftwareEncoder: MacHostVideoEncoding {
    private let encoder = MacHostMediaEncoder(specification: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: false])
    func start(_ video: VideoConfiguration, onSample: @escaping FakeEncoder.Handler) throws { try encoder.start(video, onSample: onSample) }
    func encode(_ pixels: CVPixelBuffer, captureMicroseconds: UInt64, forceIDR: Bool) throws {
        try encoder.encode(pixels, captureMicroseconds: captureMicroseconds, forceIDR: forceIDR)
        try encoder.drain()
    }
    func drain() throws { try encoder.drain() }
    func stop() { encoder.stop() }
}

private final class FakePower: MacHostPowerObserving {
    let locked = Box(false), awake = Box<[Bool]>([])
    func setKeepAwake(_ active: Bool) -> Bool { awake.update { $0.append(active) }; return true }
    func isScreenLocked() -> Bool { locked.value }
}
private final class FakePoster: MacHostInputPosting {
    let effects = Box<[HostInputEffect]>([]), trusted = Box(true)
    func isTrusted() -> Bool { trusted.value }
    func post(_ effect: HostInputEffect) -> Bool { effects.update { $0.append(effect) }; return true }
}

private func picture(_ microseconds: UInt64, shade: Int32 = 90) throws -> MacHostCapturedFrame {
    var created: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary
    try #require(CVPixelBufferCreate(nil, profile.width, profile.height, kCVPixelFormatType_32BGRA, attributes, &created) == kCVReturnSuccess)
    let pixels = try #require(created)
    CVPixelBufferLockBaseAddress(pixels, []); defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
    memset(try #require(CVPixelBufferGetBaseAddress(pixels)), shade, CVPixelBufferGetDataSize(pixels))
    return MacHostCapturedFrame(pixels: pixels, captureMicroseconds: microseconds)
}

private func eventually(_ what: Comment, isolation: isolated (any Actor)? = #isolation, _ condition: () throws -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while try !condition() {
        try #require(ContinuousClock.now < deadline, what)
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// One running host and everything a test needs to observe or push.
private final class Rig: Sendable {
    let server: MacHostServer
    let port: UInt16
    let pin: String
    let poster = FakePoster(), power = FakePower()
    let captures: Box<[FakeCapture]>, encoders: Box<[FakeEncoder]>, events: Box<[MacHostServer.Event]>, skew: Box<Duration>

    init(allowLoopback: Bool = true, early: MacHostCapturedFrame? = nil,
         makeEncoder: (@Sendable () -> any MacHostVideoEncoding)? = nil) async throws {
        let host = try HostIdentity.shared.get()
        let captures = Box<[FakeCapture]>([]), encoders = Box<[FakeEncoder]>([])
        let events = Box<[MacHostServer.Event]>([]), skew = Box(Duration.zero)
        server = try MacHostServer(
            identity: host.identity, certificateSHA256: host.pin, video: profile, bindAddress: .loopback, port: 0,
            allowLoopback: allowLoopback, input: MacHostInputSink(poster: poster), power: power,
            makeCapture: { let next = FakeCapture(early: early); captures.update { $0.append(next) }; return next },
            makeEncoder: makeEncoder ?? { let next = FakeEncoder(); encoders.update { $0.append(next) }; return next },
            now: { .now + skew.value }, onEvent: { event in events.update { $0.append(event) } })
        pin = host.pin
        self.captures = captures; self.encoders = encoders; self.events = events; self.skew = skew
        port = try await server.start()
    }
    deinit { server.stop() }

    func advance(_ duration: Duration) { skew.update { $0 += duration } }
    func grant(_ byte: UInt8, preauthorized: Bool = true) throws {
        try server.issueGrant(token: Data(repeating: byte, count: 32), lifetimeSeconds: 60, preauthorized: preauthorized)
    }
    func invitation(_ byte: UInt8) throws -> String {
        let json = try JSONSerialization.data(withJSONObject: ["v": 1, "address": "192.168.50.24", "port": 48631,
            "certificateSHA256": pin, "token": Invitation.encodeBase64URL(Data(repeating: byte, count: 32))])
        return "knot-native:v1:" + Invitation.encodeBase64URL(json)
    }
    func channel() -> TLSChannel {
        TLSChannel(endpoint: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!), pin: pin)
    }
    func viewer(_ byte: UInt8, capabilities: Int = 1) async throws -> Viewer {
        let channel = channel()
        try await channel.start()
        try await channel.send(Invitation(invitation(byte)).hello(name: "거실 Mac", capabilitiesVersion: capabilities))
        return Viewer(channel: channel, reader: NativePacketReader(channel: channel, capabilitiesVersion: capabilities))
    }
    /// Grants, connects and reads Ready.
    func streaming(_ byte: UInt8) async throws -> Viewer {
        try grant(byte)
        let viewer = try await viewer(byte)
        _ = try await viewer.ready()
        return viewer
    }
    func approval() async throws -> MacHostServer.ApprovalRequest {
        func request() -> MacHostServer.ApprovalRequest? {
            if case .approvalRequested(let request)? = events.value.last { request } else { nil }
        }
        try await eventually("approval request") { request() != nil }
        return try #require(request())
    }
}

private struct Viewer {
    let channel: TLSChannel, reader: NativePacketReader
    func next(skippingHeartbeats: Bool = true) async throws -> NativeIncoming {
        while true {
            let incoming = try await reader.next(timeout: .seconds(8))
            if skippingHeartbeats, case .heartbeat = incoming { continue }
            return incoming
        }
    }
    func ready() async throws -> Ready {
        guard case .ready(let ready) = try await next() else { throw NativeFailure.state }
        return ready
    }
    func video() async throws -> VideoPacket {
        guard case .video(let video) = try await next() else { throw NativeFailure.state }
        return video
    }
    /// The host's last word. Like the shipping viewer, this one then hangs up.
    func lastError() async throws -> String {
        guard case .error(let code) = try await next() else { throw NativeFailure.state }
        channel.close()
        return code
    }
}

private func key(_ scan: UInt16, down: Bool) throws -> Packet { try Input.key(down: down, scan: scan, extended: false) }
private let releasedA = HostInputEffect(.key(code: 0, down: false, isRepeat: false))

/// Whether the host keeps a plain TCP connection open. `TLSChannel` would only
/// report a refusal once its ten-second budget is spent.
private func accepts(port: UInt16) async throws -> Bool {
    let probe = NWConnection(to: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!), using: .tcp)
    let queue = DispatchQueue(label: "knot-native.host-probe")
    defer { probe.cancel() }
    return try await withCheckedThrowingContinuation { continuation in
        let gate = CompletionGate<Bool>(continuation)
        probe.stateUpdateHandler = { state in
            switch state {
            case .waiting, .failed: gate.finish(.success(false))
            case .ready:
                probe.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in gate.finish(.success(false)) }
                queue.asyncAfter(deadline: .now() + 1) { gate.finish(.success(true)) }
            default: break
            }
        }
        probe.start(queue: queue)
    }
}

// MARK: Handshake and video

@Test func macHostNegotiatesCapabilitiesOnlyWhenAsked() async throws {
    #expect(MacHostServer.defaultMediaPort == 48631 && MacHostServer.helloDeadlineSeconds == 10)
    let rig = try await Rig()
    for version in [1, 0] {
        try rig.grant(1, preauthorized: false)
        let viewer = try await rig.viewer(1, capabilities: version)
        let request = try await rig.approval()
        #expect(request.viewerName == "거실 Mac" && request.address == "127.0.0.1")
        rig.server.respondToApproval(UUID(), allow: true) // a stale prompt
        #expect(rig.captures.value.count == 1 - version) // nothing is captured before consent
        rig.server.respondToApproval(request.id, allow: true)
        let ready = try await viewer.ready()
        #expect(ready.width == 320 && ready.height == 240 && ready.fps == 30 && ready.bitrate == 1_000_000)
        #expect(ready.hostCapabilities == (version == 1 ? try HostReadyOffer.macOSCapabilities() : nil))
        #expect(ready.files == nil && ready.clipboardVersion == 0 && ready.videoControlVersion == 0)
        #expect(rig.events.value.last == .streaming(profile))
        viewer.channel.close()
        try await eventually("viewer left") { rig.events.value.last == .viewerEnded(nil) }
    }
}

@Test func macHostStreamsIDRThenPredictedFrames() async throws {
    // The only picture of an unchanged screen can arrive before capture has started.
    let rig = try await Rig(early: picture(1_000))
    let viewer = try await rig.streaming(1)
    let first = try await viewer.video()
    #expect(first.sequence == 1 && first.accessUnit.isIDR && first.captureMicroseconds == 1_000)
    #expect(first.accessUnit.sps.count == 1 && first.accessUnit.pps.count == 1)
    let capture = try #require(rig.captures.value.first), encoder = try #require(rig.encoders.value.first)
    capture.handlers.value?.frame(try picture(900)) // older than what was sent
    capture.handlers.value?.frame(try picture(34_000))
    let second = try await viewer.video()
    #expect(second.sequence == 2 && !second.accessUnit.isIDR && second.captureMicroseconds == 34_000)
    // The encoder loses the last change; no newer picture follows, so it is offered again.
    encoder.drops.update { $0 = 1 }
    capture.handlers.value?.frame(try picture(67_000))
    let third = try await viewer.video()
    #expect(third.sequence == 3 && third.captureMicroseconds == 67_001)

    capture.handlers.value?.end()
    #expect(try await viewer.lastError() == "capture")
    #expect(capture.stopped.value && encoder.stopped.value && rig.events.value.last == .viewerEnded(.capture))

    let other = try await rig.streaming(2)
    #expect(try await other.video().sequence == 1) // each viewer gets its own sequence and IDR
    rig.encoders.value.last?.handler.value?(.failure(.unsupported))
    #expect(try await other.lastError() == "encoder")
}

// MARK: Input

@Test func macHostInjectsInputAndReleasesItOnEveryExit() async throws {
    let rig = try await Rig()
    let viewer = try await rig.streaming(1)
    let center = HostPoint(x: 32768.0 / 65535 * 999, y: 32768.0 / 65535 * 999)
    for packet in try [
        Input.pointer(action: 1, x: 32768, y: 32768), Input.pointer(action: 2, x: 32768, y: 32768),
        Input.pointer(action: 1, x: 32768, y: 32768), Input.pointer(action: 2, x: 32768, y: 32768),
        Input.wheel(vertical: 120, horizontal: -24), Input.text("한글🙂"), key(0x1e, down: true)
    ] { try await viewer.channel.send(packet) }
    let expected: [HostInputEffect.Action] = [
        .button(.left, down: true, center, clickCount: 1), .button(.left, down: false, center, clickCount: 1),
        .button(.left, down: true, center, clickCount: 2), .button(.left, down: false, center, clickCount: 2),
        .scroll(verticalPixels: 10, horizontalPixels: -2), .text("한글🙂"), .key(code: 0, down: true, isRepeat: false)
    ]
    try await eventually("input") { rig.poster.effects.value.count == expected.count }
    #expect(rig.poster.effects.value.map(\.action) == expected)
    viewer.channel.close()
    try await eventually("viewer left") { rig.events.value.last == .viewerEnded(nil) }
    #expect(rig.poster.effects.value.count == expected.count + 1 && rig.poster.effects.value.last == releasedA)

    // Held input is gone by the time each of these has ended the viewer.
    let exits: [(String, (Viewer) async throws -> Void)] = [
        ("capture", { _ in
            rig.server.setScreenLocked(true)
            #expect(rig.poster.effects.value.last == releasedA)
        }),
        ("input", { rig.poster.trusted.update { $0 = false }; try await $0.channel.send(Packet(kind: .heartbeat)) }),
        ("protocol", { try await $0.channel.send(Packet(kind: .qualityPreference, payload: Data([1]))) }),
        ("timeout", { _ in rig.advance(.seconds(10)) }),
        ("closed", { _ in
            rig.server.stop()
            #expect(rig.poster.effects.value.last == releasedA)
        })
    ]
    for (index, (code, leave)) in exits.enumerated() {
        let viewer = try await rig.streaming(UInt8(index + 2)), before = rig.poster.effects.value.count
        try await viewer.channel.send(key(0x1e, down: true))
        try await eventually("key down") { rig.poster.effects.value.count == before + 1 }
        try await leave(viewer)
        #expect(try await viewer.lastError() == code)
        #expect(rig.poster.effects.value.count == before + 2 && rig.poster.effects.value.last == releasedA, "\(code)")
        #expect(rig.captures.value.last?.stopped.value == true && rig.encoders.value.last?.stopped.value == true)
        rig.server.setScreenLocked(false); rig.poster.trusted.update { $0 = true }
    }
    #expect(rig.power.awake.value == [true, false])
    await #expect(throws: NativeFailure.state) { _ = try await rig.server.start() }
    #expect(try await !accepts(port: rig.port))
}

// MARK: Refusals and deadlines

@Test func macHostRefusesBadTokensAndConsent() async throws {
    let rig = try await Rig()
    let early = try await rig.viewer(9)
    guard case .error("auth") = try await early.next() else { Issue.record("a token nobody issued"); return }
    // The host hangs up by itself on a viewer that does not.
    await #expect(throws: (any Error).self) { _ = try await early.channel.readExactly(1, timeout: .seconds(8)) }
    try rig.grant(1, preauthorized: false)
    #expect(try await rig.viewer(9).lastError() == "auth")
    let declined = try await rig.viewer(1) // a wrong guess did not burn the real token
    let request = try await rig.approval()
    #expect(try await rig.viewer(1).lastError() == "auth") // a replay does not disturb its owner
    rig.server.respondToApproval(request.id, allow: false)
    #expect(try await declined.lastError() == "declined")

    try rig.grant(2)
    rig.advance(.seconds(60))
    #expect(try await rig.viewer(2).lastError() == "expired")

    try rig.grant(3, preauthorized: false)
    let eager = try await rig.viewer(3)
    _ = try await rig.approval()
    try await eager.channel.send(Packet(kind: .releaseAll)) // the real viewer may send this while waiting
    try await eager.channel.send(key(0x1e, down: true))
    #expect(try await eager.lastError() == "protocol")
    #expect(rig.captures.value.isEmpty && rig.poster.effects.value.isEmpty)
}

@Test func macHostAnswersBusyWhileLockedAndRecovers() async throws {
    let rig = try await Rig()
    try rig.grant(1, preauthorized: false)
    let waiting = try await rig.viewer(1)
    let request = try await rig.approval()
    rig.server.setScreenLocked(true)
    #expect(try await waiting.lastError() == "busy")
    rig.server.respondToApproval(request.id, allow: true) // too late
    #expect(try await rig.viewer(1).lastError() == "busy" && rig.captures.value.isEmpty)
    rig.server.setScreenLocked(false)
    let back = try await rig.streaming(2)

    // The login session is watched too, in case nobody calls `setScreenLocked`.
    rig.power.locked.update { $0 = true }
    #expect(try await back.lastError() == "capture")
    #expect(throws: HostErrorCode.busy) { try rig.grant(3) }
    rig.power.locked.update { $0 = false }
    try await eventually("unlock") { (try? rig.grant(3)) != nil }
    let again = try await rig.viewer(3)
    #expect(try await again.ready().hostCapabilities?.hostOS == .macos)
    again.channel.close()
}

@Test func macHostKeepsWaitingViewersAliveWithinBudgets() async throws {
    let rig = try await Rig()
    let silent = rig.channel()
    try await silent.start()
    try rig.grant(1, preauthorized: false)
    let viewer = try await rig.viewer(1)
    _ = try await rig.approval()
    rig.advance(.seconds(2))
    guard case .heartbeat = try await viewer.next(skippingHeartbeats: false) else { Issue.record("no heartbeat"); return }
    rig.advance(.seconds(8)) // the connection that never said hello is ten seconds old
    #expect(try await silent.readExactly(5) == HostErrorPacket.packet(.timeout).encoded.prefix(5))
    #expect(rig.events.value.count == 1) // the waiting viewer is unaffected
    rig.advance(.seconds(50))
    #expect(try await viewer.lastError() == "timeout")
    silent.close()
}

@Test func macHostAdmitsOnlyPrivateOrPermittedPeers() async throws {
    func address(_ text: String, loopback: Bool) throws -> String? {
        MacHostServer.admittedAddress(.hostPort(host: .ipv4(try #require(IPv4Address(text))), port: 1), allowLoopback: loopback)
    }
    for good in ["10.0.0.1", "172.16.0.9", "192.168.50.24", "100.64.0.1"] { #expect(try address(good, loopback: false) == good) }
    for bad in ["8.8.8.8", "172.32.0.1", "169.254.1.1", "100.128.0.1", "0.0.0.0"] { #expect(try address(bad, loopback: true) == nil) }
    #expect(try address("127.0.0.1", loopback: false) == nil && address("127.0.0.1", loopback: true) == "127.0.0.1")
    #expect(MacHostServer.admittedAddress(.hostPort(host: .ipv6(.loopback), port: 1), allowLoopback: true) == nil)

    let strict = try await Rig(allowLoopback: false), open = try await Rig()
    #expect(try await !accepts(port: strict.port))
    #expect(try await accepts(port: open.port))
    let host = try HostIdentity.shared.get()
    #expect(throws: NativeFailure.trust) { // a pin that is not this certificate's
        _ = try MacHostServer(identity: host.identity, certificateSHA256: String(repeating: "0", count: 64), onEvent: { _ in })
    }
}

// MARK: Capture and the whole viewer

@Test func screenCaptureIsInertUntilStarted() async throws {
    let capture = MacHostScreenCapture()
    #expect(capture.isInert)
    capture.stop() // a stopped run never starts, so this cannot prompt either
    await #expect(throws: HostErrorCode.capture) { _ = try await capture.start(profile, onFrame: { _ in }, onEnd: {}) }

    let limit = VideoConfiguration(width: 3840, height: 2160, fps: 60, bitrate: 40_000_000)
    func size(_ width: Double, _ height: Double, _ scale: Double) throws -> [Int] {
        let source = try MacHostScreenCapture.source(frame: CGRect(x: -5, y: 7, width: width, height: height), pixelsPerPoint: scale, within: limit)
        #expect(source.bounds == (try HostDisplayBounds(x: -5, y: 7, width: width, height: height)) && source.video.fps == 60)
        return [source.video.width, source.video.height]
    }
    #expect(try size(1920, 1080, 2) == [3840, 2160] && size(1512, 982, 2) == [3024, 1964]) // never enlarged
    #expect(try size(3008, 1692, 2) == [3840, 2160] && size(1728, 1117, 2) == [3340, 2160] && size(1000, 2000, 2) == [1080, 2160])
    #expect(throws: (any Error).self) { _ = try size(1920, 1080, 0) }
    let configuration = MacHostScreenCapture.configuration(limit)
    #expect(configuration.width == 3840 && configuration.height == 2160 && configuration.showsCursor && !configuration.capturesAudio)
    #expect(configuration.pixelFormat == kCVPixelFormatType_32BGRA && configuration.minimumFrameInterval == CMTime(value: 1, timescale: 60))
}

@MainActor private final class Screen: NativePresenter {
    var onFailure: (() -> Void)?
    var shown: [CGSize] = []
    func display(_ image: CVPixelBuffer) -> PresentationResult {
        shown.append(CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))); return .presented
    }
    func clear() {}
    func forgetHeldKeys() {}
}

/// Generated pixels go through the real encoder, server, TLS, reader and decoder.
@Test @MainActor func macViewerSessionStreamsFromTheMacHost() async throws {
    let rig = try await Rig(makeEncoder: { SoftwareEncoder() })
    try rig.grant(1, preauthorized: false)
    let screen = Screen(), model = SessionModel(makeChannel: { _ in rig.channel() })
    model.surface = screen
    model.review(try rig.invitation(1)); model.connect()
    let request = try await rig.approval()
    #expect(request.viewerName == model.viewerLabel && model.hostCapabilities == nil)
    rig.server.respondToApproval(request.id, allow: true)
    try await eventually("ready") { model.phase == .decoding }
    #expect(model.hostCapabilities?.hostOS == .macos && model.videoSize == CGSize(width: 320, height: 240))
    for frame in 1...4 {
        rig.captures.value.first?.handlers.value?.frame(try picture(UInt64(frame) * 33_333, shade: Int32(frame * 50)))
        try await eventually("picture \(frame)") { screen.shown.count >= frame }
    }
    #expect(model.phase == .streaming && screen.shown.allSatisfy { $0 == CGSize(width: 320, height: 240) })
    #expect(model.send(try key(0x1e, down: true)) && model.sendCommittedText("안녕"))
    try await eventually("input") { rig.poster.effects.value.count == 2 }
    #expect(rig.poster.effects.value.map(\.action) == [.key(code: 0, down: true, isRepeat: false), .text("안녕")])
    model.disconnect()
    try await eventually("host noticed") { rig.events.value.last == .viewerEnded(nil) }
    #expect(rig.poster.effects.value.last == releasedA && rig.captures.value.first?.stopped.value == true)
}
