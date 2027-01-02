// SPDX-License-Identifier: GPL-3.0-only
import CoreGraphics
import CoreVideo
import Foundation
import IOKit.pwr_mgt
import Synchronization
import Testing
import VideoToolbox
@testable import KnotNativeCore
@testable import KnotNativeHost
@testable import KnotNativePreview

// Fresh bytes only. Nothing here reads a real session, desktop, key or token.
private let tokenData = Data(repeating: 0x5a, count: 32)
private let tokenText = Invitation.encodeBase64URL(tokenData)
private let start = ContinuousClock.now
private func at(_ seconds: Double) -> ContinuousClock.Instant { start + .milliseconds(Int64(seconds * 1000)) }

private func helloData(_ overrides: [String: Any?] = [:]) throws -> Data {
    var fields: [String: Any] = ["v": 1, "token": tokenText, "name": "개발 Mac"]
    for (key, value) in overrides { fields[key] = value }
    return try JSONSerialization.data(withJSONObject: fields)
}
private func hello(files: Bool = false, video: Bool = false, capabilities: Bool = false) throws -> HostHello {
    var fields: [String: Any?] = [:]
    if files { fields["filesVersion"] = 2 }
    if video { fields["videoControlVersion"] = 1 }
    if capabilities { fields["capabilitiesVersion"] = 1 }
    return try HostHello(helloData(fields))
}
private let profile = VideoConfiguration(width: 2560, height: 1440, fps: 60, bitrate: 25_000_000)

// MARK: Hello

@Test func hostHelloAcceptsWhatTheMacViewerSends() throws {
    let json = try JSONSerialization.data(withJSONObject: [
        "v": 1, "address": "192.168.50.24", "port": 48631, "token": tokenText,
        "certificateSHA256": String(repeating: "ab", count: 32)
    ])
    let invitation = try Invitation("knot-native:v1:" + Invitation.encodeBase64URL(json))
    let full = try HostHello(invitation.hello(name: "거실 Mac", videoControlVersion: 1, capabilitiesVersion: 1).payload)
    #expect(full.token == tokenData && full.name == "거실 Mac")
    #expect(full.wantsFiles && full.wantsVideoControl && full.wantsCapabilities)
    let legacy = try HostHello(helloData())
    #expect(!legacy.wantsFiles && !legacy.wantsVideoControl && !legacy.wantsCapabilities)
    #expect(try HostHello(helloData(["name": String(repeating: "a", count: 64)])).name.utf8.count == 64)
}

@Test func hostHelloFailsClosedWithTheWindowsCodes() throws {
    let malformed: [[String: Any?]] = [
        ["v": 2], ["v": "1"], ["v": nil], ["token": nil], ["name": nil], ["token": 7], ["extra": 1],
        ["filesVersion": 1], ["filesVersion": true], ["videoControlVersion": 2], ["capabilitiesVersion": 0],
        ["name": ""], ["name": String(repeating: "한", count: 22)], ["name": "a\nb"], ["name": "a\u{202e}b"],
        ["name": "a\u{2028}b"], ["name": "a\u{0}b"]
    ]
    for fields in malformed {
        #expect(throws: HostErrorCode.protocol, "\(fields)") { _ = try HostHello(helloData(fields)) }
    }
    let raw = [
        "", "[]", "{}", #"{"v":1,"v":1,"token":"\#(tokenText)","name":"a"}"#,
        #"{"v":1.0,"token":"\#(tokenText)","name":"a"}"#, #"{"v":1,"token":"\#(tokenText)","name":"\ud800"}"#,
        #"{"v":1,"token":"\#(tokenText)","name":"a"}x"#, #"{"v":1,"token":"\#(tokenText)","name":{"a":1}}"#
    ]
    for text in raw { #expect(throws: HostErrorCode.protocol, "\(text)") { _ = try HostHello(Data(text.utf8)) } }
    let oversized = try helloData() + Data(repeating: 0x20, count: HostHello.maximumBytes)
    #expect(throws: HostErrorCode.protocol) { _ = try HostHello(oversized) }

    // 43 characters whose unused low bits are set decode to 32 bytes but are not canonical.
    let nonCanonical = String(tokenText.dropLast()) + "p"
    for token in ["", String(tokenText.dropLast()), tokenText + "A", String(repeating: "+", count: 43), nonCanonical] {
        #expect(throws: HostErrorCode.auth, "\(token)") { _ = try HostHello(helloData(["token": token])) }
    }
}

// MARK: Ready

@Test func hostReadyRoundTripsThroughTheViewer() throws {
    let files = try NativeFileOffer(port: 48634, token: tokenText, rootName: "Knot \"파일\"/A")
    let asked = try hello(files: true, video: true, capabilities: true)
    let packet = try HostReadyOffer(video: profile, for: asked, files: files, clipboard: true, quality: true,
                                    trusted: true, videoControl: true).packet()
    let (kind, size) = try Packet.serverHeader(packet.encoded.prefix(5))
    #expect(kind == .ready && size == packet.payload.count)
    var receiver = ReceiveState(videoControlVersion: 1, capabilitiesVersion: 1)
    #expect(try receiver.accept(packet) == nil)
    let ready = try #require(receiver.ready)
    #expect(ready.width == 2560 && ready.height == 1440 && ready.fps == 60 && ready.bitrate == 25_000_000)
    #expect(ready.hostCapabilities == (try HostCapabilities(hostOS: .macos, codecs: [.h264], pointerModes: [.absolute])))
    #expect(ready.files == files && ready.clipboardVersion == 1 && ready.qualityVersion == 1)
    #expect(ready.trustedVersion == 1 && ready.videoControlVersion == 1)
}

@Test func hostReadyOmitsWhatALegacyViewerDidNotRequest() throws {
    let files = try NativeFileOffer(port: 48634, token: tokenText, rootName: "Files")
    let packet = try HostReadyOffer(video: profile, for: hello(), files: files, quality: true, videoControl: true).packet()
    var legacy = ReceiveState()
    _ = try legacy.accept(packet)
    let ready = try #require(legacy.ready)
    #expect(ready.hostCapabilities == nil && ready.files == nil && ready.videoControlVersion == 0)
    let minimal = try HostReadyOffer(video: profile, for: hello()).packet()
    _ = try StrictJSON.object(minimal.payload, keys: ["v", "codec", "width", "height", "fps", "bitrate", "hardwareEncoder"], limit: 4096)
}

@Test func hostReadyRejectsInvalidOffers() throws {
    let asked = try hello(video: true, capabilities: true)
    for bad in [VideoConfiguration(width: 1921, height: 1080, fps: 60, bitrate: 20_000_000),
                VideoConfiguration(width: 3842, height: 2160, fps: 60, bitrate: 20_000_000),
                VideoConfiguration(width: 1920, height: 1080, fps: 0, bitrate: 20_000_000),
                VideoConfiguration(width: 1920, height: 1080, fps: 61, bitrate: 20_000_000),
                VideoConfiguration(width: 1920, height: 1080, fps: 60, bitrate: 999_999),
                VideoConfiguration(width: 1920, height: 1080, fps: 60, bitrate: 40_000_001)] {
        #expect(throws: NativeFailure.malformed) { _ = try HostReadyOffer(video: bad, for: asked) }
    }
    let windows = try HostCapabilities(hostOS: .windows, codecs: [.h264], pointerModes: [.absolute])
    #expect(throws: NativeFailure.malformed) { _ = try HostReadyOffer(video: profile, for: asked, capabilities: windows) }
    #expect(throws: NativeFailure.malformed) { _ = try HostReadyOffer(video: profile, for: asked, videoControl: true) }
}

// MARK: Video and errors

private let sps = Data([0x67, 0x64, 0, 0x1f, 0xac]), pps = Data([0x68, 0xee, 0x3c, 0x80])
private let idr = Data([0x65, 0x88, 0x84, 0x21]), slice = Data([0x41, 0x9a, 0x02]), sei = Data([0x06, 5, 1, 0x80])
private func avcc(_ nals: [Data], lengthBytes: Int = 4) -> Data {
    nals.reduce(into: Data()) { data, nal in
        for shift in (0..<lengthBytes).reversed() { data.append(UInt8(truncatingIfNeeded: nal.count >> (shift * 8))) }
        data.append(nal)
    }
}

@Test func hostVideoRoundTripsIDRThenPredictedFrame() throws {
    var builder = HostVideoFrameBuilder()
    var receiver = ReceiveState()
    _ = try receiver.accept(HostReadyOffer(video: profile, for: hello()).packet())
    // A slice of a larger buffer has a nonzero start index.
    let key = try HostVideoFrameBuilder.frame(avcc: (Data([9]) + avcc([sei, idr])).dropFirst(), sps: [sps], pps: [pps])
    #expect(key.isIDR)
    let first = try builder.packet(key, captureMicroseconds: 0x0102_0304_0506_0708)
    #expect(first.payload.prefix(17) == Data([0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 3, 4, 5, 6, 7, 8, 1]))
    let decoded = try #require(try receiver.accept(first))
    #expect(decoded.accessUnit.nals == [sps, pps, sei, idr] && decoded.accessUnit.isIDR)
    #expect(decoded.captureMicroseconds == 0x0102_0304_0506_0708)

    let predicted = try HostVideoFrameBuilder.frame(avcc: avcc([slice]), sps: [sps], pps: [pps])
    let second = try builder.packet(predicted, captureMicroseconds: 2)
    #expect(second.payload[16] == 0)
    let next = try #require(try receiver.accept(second))
    #expect(next.sequence == 2 && next.accessUnit.nals == [slice] && !next.accessUnit.isIDR)
    #expect(builder.sequence == 2)
    #expect(throws: NativeFailure.malformed) { _ = try receiver.accept(second) }
}

@Test func hostVideoKeepsInBandSetsAndShortLengths() throws {
    for bytes in [1, 2, 4] {
        let frame = try HostVideoFrameBuilder.frame(avcc: avcc([sps, pps, idr], lengthBytes: bytes), lengthBytes: bytes, sps: [sps], pps: [pps])
        #expect(try AccessUnit(annexB: frame.annexB).nals == [sps, pps, idr])
    }
}

@Test func hostVideoRejectsMalformedSamples() throws {
    let bad: [Data] = [
        Data(), Data([0, 0, 0]), Data([0, 0, 0, 0]), Data([0, 0, 0, 9, 0x65]), avcc([idr]) + Data([0, 0]),
        avcc([sei]), avcc([Data([0xe5, 1])]), avcc([Data([0x78, 1])]), avcc([Data([0x41, 1, 0, 0, 1, 0x41, 2])]),
        Data([0xff, 0xff, 0xff, 0xff, 0x65])
    ]
    for data in bad { #expect(throws: NativeFailure.malformed, "\(Array(data))") { _ = try HostVideoFrameBuilder.frame(avcc: data, sps: [sps], pps: [pps]) } }
    for sets in [([], [pps]), ([sps], []), ([Data()], [pps])] as [([Data], [Data])] {
        #expect(throws: NativeFailure.malformed) { _ = try HostVideoFrameBuilder.frame(avcc: avcc([idr]), sps: sets.0, pps: sets.1) }
    }
    #expect(throws: NativeFailure.malformed) { _ = try HostVideoFrameBuilder.frame(avcc: avcc([slice]), lengthBytes: 3, sps: [], pps: []) }
    #expect(throws: NativeFailure.malformed) { _ = try HostEncodedFrame(annexB: Data([0, 0, 0, 1]) + idr) }
    let large = avcc([Data([0x41]) + Data(repeating: 0xff, count: HostVideoFrameBuilder.maximumFrameBytes)])
    #expect(throws: NativeFailure.oversized) { _ = try HostVideoFrameBuilder.frame(avcc: large, sps: [], pps: []) }
}

@Test func hostErrorsAreTheViewersClosedSet() throws {
    #expect(Set(HostErrorCode.allCases.map(\.rawValue)) ==
        ["auth", "expired", "declined", "busy", "capture", "encoder", "input", "protocol", "timeout", "closed"])
    for code in HostErrorCode.allCases {
        let packet = HostErrorPacket.packet(code)
        #expect(packet.payload == Data("{\"code\":\"\(code.rawValue)\"}".utf8))
        var receiver = ReceiveState()
        #expect(try receiver.accept(packet) == nil)
        #expect(try HostErrorPacket.packet(code: code.rawValue) == packet)
    }
    for code in ["", "Auth", "rejected", "busy\""] {
        #expect(throws: NativeFailure.malformed) { _ = try HostErrorPacket.packet(code: code) }
    }
}

// MARK: Viewer input

@Test func hostClientPacketDecodesEveryInputBuilder() throws {
    #expect(try HostClientPacket(Input.key(down: true, scan: 0x1d, extended: true)) == .key(scan: 0x1d, extended: true, down: true))
    #expect(try HostClientPacket(Input.key(down: false, scan: 255, extended: false)) == .key(scan: 255, extended: false, down: false))
    #expect(try HostClientPacket(Input.text("\u{feff}한글🙂")) == .text("\u{feff}한글🙂"))
    let actions: [HostPointerAction] = [.move, .down(.left), .up(.left), .down(.right), .up(.right), .down(.middle), .up(.middle)]
    for (wire, action) in actions.enumerated() {
        #expect(try HostClientPacket(Input.pointer(action: UInt8(wire), x: 65535, y: 258)) == .pointer(action, x: 65535, y: 258))
    }
    #expect(try HostClientPacket(Input.wheel(vertical: -1200, horizontal: 1200)) == .wheel(vertical: -1200, horizontal: 1200))
    #expect(try HostClientPacket(Packet(kind: .releaseAll)) == .releaseAll)
    #expect(try HostClientPacket(Packet(kind: .heartbeat)) == .heartbeat)
}

@Test func hostClientPacketRejectsOutOfBoundsInput() {
    var wheel = Data(); wheel.appendBE(Int32(1201)); wheel.appendBE(Int32(0))
    let bad: [(Kind, Data)] = [
        (.key, Data([2, 0, 1, 0])), (.key, Data([1, 0, 1, 2])), (.key, Data([1, 0, 0, 0])), (.key, Data([1, 1, 0, 0])), (.key, Data([1, 0, 1])),
        (.text, Data()), (.text, Data([0xff])), (.text, Data([0xed, 0xa0, 0x80])), (.text, Data([0x61, 0])),
        (.text, Data(repeating: 0x61, count: 513)), (.text, Data(repeating: 0x61, count: 1025)),
        (.pointer, Data([7, 0, 0, 0, 0])), (.pointer, Data([0, 0, 0, 0])), (.wheel, wheel), (.wheel, Data(count: 7)),
        (.releaseAll, Data([0])), (.heartbeat, Data([0])), (.hello, Data([0])), (.video, Data(count: 18)), (.error, Data([0]))
    ]
    for (kind, payload) in bad {
        #expect(throws: HostErrorCode.protocol, "\(kind) \(payload.count)") { _ = try HostClientPacket(Packet(kind: kind, payload: payload)) }
    }
}

@Test func clientHeadersAreBoundedBeforeAnyAllocation() throws {
    func header(_ kind: UInt8, _ size: UInt32) -> Data { var data = Data([kind]); data.appendBE(size); return data }
    for packet in [try Input.key(down: true, scan: 1, extended: false), try Input.text("a"), Packet(kind: .heartbeat)] {
        let parsed = try Packet.clientHeader(packet.encoded.prefix(5), expectsHello: false)
        #expect(parsed.kind == packet.kind && parsed.size == packet.payload.count)
    }
    #expect(try Packet.clientHeader(header(1, 4096), expectsHello: true).size == 4096)
    let bad: [(Data, Bool)] = [(header(1, 0), true), (header(1, 4097), true), (header(1, 10), false), (header(0x25, 0), true),
        (header(0x21, 1025), false), (header(0x20, .max), false), (header(3, 18), false), (header(0x30, 17), false),
        (header(0xee, 0), false), (Data([0x25, 0, 0, 0]), false)]
    for (bytes, hello) in bad {
        #expect(throws: HostErrorCode.protocol, "\(Array(bytes))") { _ = try Packet.clientHeader(bytes, expectsHello: hello) }
    }
}

@Test func inputRateAllowsABurstButNotAFlood() {
    var limiter = HostInputRateLimiter()
    func admitted(of count: Int, at seconds: Double) -> Int { (0..<count).count { _ in limiter.admit(now: at(seconds)) } }
    #expect(admitted(of: 1100, at: 0) == 1000)
    #expect(admitted(of: 600, at: 1) == 500)
    #expect(admitted(of: 1, at: 0.5) == 0) // a clock that went back earns nothing
    #expect(admitted(of: 1100, at: 900) == 1000)
}

@Test func capsLockReachesTheHostButStaysLocalInTheViewer() throws {
    #expect(WindowsScanCodes.macKeyCode(scan: 0x3a, extended: false) == 57 && WindowsScanCodes.macKeyCode(scan: 0x3a, extended: true) == nil)
    var state = try inputState()
    #expect(state.apply(.key(scan: 0x3a, extended: false, down: true)) == [HostInputEffect(.key(code: 57, down: true, isRepeat: false))])
    #expect(state.releaseAll() == [up(57)])
    for textMode in [true, false] {
        #expect(MacKeyboardRouting.route(keyCode: 57, modifiers: [], textMode: textMode, hasMarkedText: false, ownsPhysicalDown: false) == .localCapsLock)
    }
}

@Test func scanCodesReverseToTheSameMacKey() {
    for (code, entry) in WindowsScanCodes.map {
        #expect(WindowsScanCodes.macKeyCode(scan: entry.0, extended: entry.1) == code)
    }
    #expect(WindowsScanCodes.macKeyCode(scan: 0x38, extended: false) == 58 && WindowsScanCodes.macKeyCode(scan: 0x38, extended: true) == 61)
    #expect(WindowsScanCodes.macKeyCode(scan: 0x1e, extended: true) == nil && WindowsScanCodes.macKeyCode(scan: 0xff, extended: false) == nil)
}

private func inputState() throws -> HostInputState {
    HostInputState(bounds: try HostDisplayBounds(x: -1920, y: 100, width: 1920, height: 1080))
}
private func key(_ code: UInt16, down: Bool) throws -> HostClientPacket {
    let entry = try #require(WindowsScanCodes.map[code])
    return .key(scan: entry.0, extended: entry.1, down: down)
}

@Test func inputStateMapsCoordinatesInsideTheCapturedDisplay() throws {
    var state = try inputState()
    #expect(state.apply(.pointer(.move, x: 0, y: 0)) == [HostInputEffect(.move(HostPoint(x: -1920, y: 100)))])
    #expect(state.apply(.pointer(.move, x: 65535, y: 65535)) == [HostInputEffect(.move(HostPoint(x: -1, y: 1179)))])
    for (width, height) in [(0.0, 10.0), (10, -1), (.nan, 10), (.infinity, 10)] {
        #expect(throws: NativeFailure.malformed) { _ = try HostDisplayBounds(x: 0, y: 0, width: width, height: height) }
    }
}

@Test func inputStateReleasesExactlyWhatIsHeld() throws {
    var state = try inputState()
    #expect(state.releaseAll().isEmpty)
    #expect(try state.apply(key(8, down: false)).isEmpty) // never pressed here
    #expect(state.apply(.pointer(.up(.left), x: 1, y: 1)).isEmpty)
    #expect(state.apply(.key(scan: 0xff, extended: false, down: true)).isEmpty && state.isIdle)

    #expect(try state.apply(key(55, down: true)) == [HostInputEffect(.key(code: 55, down: true, isRepeat: false), modifiers: .command)])
    _ = try state.apply(key(8, down: true))
    #expect(try state.apply(key(8, down: true)) == [HostInputEffect(.key(code: 8, down: true, isRepeat: true), modifiers: .command)])
    _ = state.apply(.pointer(.down(.left), x: 0, y: 0))
    _ = state.apply(.pointer(.down(.right), x: 0, y: 0))
    let far = HostPoint(x: -1, y: 1179)
    #expect(state.apply(.pointer(.move, x: 65535, y: 65535)) == [HostInputEffect(.drag(.left, far), modifiers: .command)])
    #expect(state.heldKeys == [55, 8] && state.heldButtons == [.left, .right])

    #expect(state.apply(.releaseAll) == [
        HostInputEffect(.button(.right, down: false, far), modifiers: .command),
        HostInputEffect(.button(.left, down: false, far), modifiers: .command),
        HostInputEffect(.key(code: 8, down: false, isRepeat: false), modifiers: .command),
        HostInputEffect(.key(code: 55, down: false, isRepeat: false))
    ])
    #expect(state.isIdle && state.releaseAll().isEmpty)
}

@Test func inputStateScrollsPreciselyAndSplitsText() throws {
    var state = try inputState()
    #expect(state.apply(.wheel(vertical: 7, horizontal: 0)).isEmpty)
    #expect(state.apply(.wheel(vertical: 7, horizontal: -24)) == [HostInputEffect(.scroll(verticalPixels: 1, horizontalPixels: -2))])
    #expect(state.apply(.heartbeat).isEmpty)
    let text = String(repeating: "a", count: 19) + "🙂" + String(repeating: "👩‍👩‍👧‍👦", count: 3)
    let chunks = HostInputState.chunks(text)
    #expect(chunks.joined() == text && chunks.allSatisfy { $0.utf16.count <= HostInputState.textChunkUnits })
    #expect(chunks[0] == String(repeating: "a", count: 19))
}

/// Click counts of every button event, in order.
private func clickCounts(_ effects: [HostInputEffect]) -> [Int] {
    effects.compactMap { if case .button(_, _, _, let count) = $0.action { count } else { nil } }
}

@Test func inputStateCountsClicksLikeALocalMouse() throws {
    // One wire unit is about 0.029 points here, so 100 units stay within 5 points.
    func run(_ steps: [(HostPointerAction, UInt16, Double)]) throws -> [Int] {
        var state = try inputState()
        return clickCounts(steps.flatMap { state.apply(.pointer($0.0, x: $0.1, y: 0), now: at($0.2)) })
    }
    let l = HostPointerAction.down(.left), u = HostPointerAction.up(.left)
    #expect(try run([(l, 0, 0), (u, 0, 0.05), (.move, 90, 0.1), (l, 100, 0.2), (u, 100, 0.25), (l, 0, 0.6), (u, 0, 0.7)]) == [1, 1, 2, 2, 3, 3])
    #expect(try run([(l, 0, 0), (u, 0, 0.1), (l, 0, 0.5), (u, 0, 0.9), (l, 0, 1.01), (u, 0, 1.1)]) == [1, 1, 2, 2, 1, 1]) // press to press
    #expect(try run([(l, 0, 0), (u, 0, 0.1), (l, 300, 0.2), (u, 300, 0.3)]) == [1, 1, 1, 1]) // another spot
    #expect(try run([(l, 0, 0), (u, 0, 0.1), (.move, 300, 0.15), (.move, 0, 0.2), (l, 0, 0.25)]) == [1, 1, 1]) // left and came back
    #expect(try run([(l, 0, 0), (u, 0, 0.1), (.down(.right), 0, 0.2), (.up(.right), 0, 0.3), (l, 0, 0.4)]) == [1, 1, 1, 1, 1])
    #expect(try run([(l, 0, 1), (u, 0, 1.1), (l, 0, 0.9)]) == [1, 1, 1]) // a clock that went back
    // A double-click drag selects words: its release still ends press number two.
    #expect(try run([(l, 0, 0), (u, 0, 0.1), (l, 0, 0.2), (.move, 900, 0.3), (u, 900, 0.4), (l, 900, 0.45)]) == [1, 1, 2, 2, 1])

    var state = try inputState()
    for step in [l, u, l] { _ = state.apply(.pointer(step, x: 0, y: 0), now: at(0)) }
    #expect(clickCounts(state.releaseAll()) == [2])
    #expect(clickCounts(state.apply(.pointer(l, x: 0, y: 0), now: at(0.1))) == [1]) // a forced release starts over
    let point = HostPoint(x: 1, y: 2)
    let event = try #require(LiveMacHostInputPoster.events(for: HostInputEffect(.button(.left, down: true, point, clickCount: 2)))?.first)
    #expect(event.getIntegerValueField(.mouseEventClickState) == 2)
}

@Test func horizontalWheelKeepsTheViewersSign() throws {
    // AppKit's positive deltas mean up and left. CGEvent reads back the same signs.
    let packet = try HostClientPacket(#require(Input.scroll(vertical: 3, horizontal: -5, precise: true)))
    #expect(HostInputState.horizontalWheelSign == 1 && packet == .wheel(vertical: 36, horizontal: -60))
    var state = try inputState()
    let effect = try #require(state.apply(packet).first)
    #expect(effect.action == .scroll(verticalPixels: 3, horizontalPixels: -5))
    let event = try #require(LiveMacHostInputPoster.events(for: effect)?.first)
    #expect(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 3)
    #expect(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == -5)
}

// MARK: Session lifecycle

private func waiting(preauthorized: Bool = false) throws -> HostSessionStateMachine {
    var host = HostSessionStateMachine()
    try host.issueGrant(token: tokenData, lifetimeSeconds: 30, preauthorized: preauthorized, now: at(0))
    try host.claim(tokenData, now: at(1))
    return host
}

@Test func sessionClaimIsSingleUse() throws {
    #expect(HostSessionStateMachine.approvalTimeoutSeconds == 60 && HostSessionStateMachine.clientSilenceSeconds == 10)
    var host = HostSessionStateMachine()
    #expect(throws: HostErrorCode.auth) { try host.claim(tokenData, now: at(0)) } // nothing issued
    try host.issueGrant(token: tokenData, lifetimeSeconds: 30, preauthorized: false, now: at(0))
    #expect(throws: HostErrorCode.busy) { try host.issueGrant(token: tokenData, lifetimeSeconds: 30, preauthorized: false, now: at(1)) }
    var wrong = tokenData; wrong[31] ^= 1
    for candidate in [wrong, Data(), tokenData.dropLast(), tokenData + [0]] {
        #expect(throws: HostErrorCode.auth) { try host.claim(candidate, now: at(1)) }
    }
    #expect(host.state == .idle) // a wrong guess does not burn the real token
    try host.claim(tokenData, now: at(2))
    #expect(host.state == .waitingApproval && !host.isApproved)
    #expect(throws: HostErrorCode.auth) { try host.claim(tokenData, now: at(3)) }
    #expect(host.state == .waitingApproval)
    host.clientDisconnected()
    #expect(throws: HostErrorCode.auth) { try host.claim(tokenData, now: at(4)) }
}

@Test func sessionRejectsExpiredAndInvalidGrants() throws {
    for late in [30.0, 31, -1] { // -1: a clock that went backwards
        var host = HostSessionStateMachine()
        try host.issueGrant(token: tokenData, lifetimeSeconds: 30, preauthorized: false, now: at(0))
        #expect(throws: HostErrorCode.expired) { try host.claim(tokenData, now: at(late)) }
        #expect(throws: HostErrorCode.auth) { try host.claim(tokenData, now: at(1)) }
    }
    var host = HostSessionStateMachine()
    #expect(throws: NativeFailure.malformed) { try host.issueGrant(token: Data(count: 31), lifetimeSeconds: 30, preauthorized: false, now: at(0)) }
    for seconds in [Int64(0), 121] {
        #expect(throws: NativeFailure.malformed) { try host.issueGrant(token: tokenData, lifetimeSeconds: seconds, preauthorized: false, now: at(0)) }
    }
    try host.issueGrant(token: tokenData, lifetimeSeconds: 30, preauthorized: false, now: at(0))
    host.revokeGrant()
    #expect(throws: HostErrorCode.auth) { try host.claim(tokenData, now: at(1)) }
}

@Test func sessionTimeoutsUseTheirOwnBudgets() throws {
    var host = try waiting() // claimed at 1s
    #expect(throws: HostErrorCode.declined) { try host.beginStreaming(now: at(2)) }
    #expect(host.evaluate(now: at(60.9)) == nil)
    #expect(host.evaluate(now: at(61)) == .timeout && host.state == .idle)
    #expect(host.evaluate(now: at(62)) == nil) // reported once

    host = try waiting()
    #expect(throws: HostErrorCode.timeout) { try host.approve(now: at(61)) }
    #expect(host.state == .idle)

    host = try waiting()
    try host.approve(now: at(50))
    #expect(host.evaluate(now: at(109)) == nil) // media start has its own 60 s
    try host.beginStreaming(now: at(109))
    #expect(host.state == .streaming && host.evaluate(now: at(118.9)) == nil)
    host.noteClientActivity(now: at(118))
    host.noteClientActivity(now: at(112)) // late delivery cannot move it back
    #expect(host.evaluate(now: at(127.9)) == nil)
    #expect(host.evaluate(now: at(128)) == .timeout && host.state == .idle && host.keepsRegisteredWaiting)
}

@Test func sessionDeclineAndStop() throws {
    var host = try waiting()
    #expect(host.decline() == .declined && host.state == .idle && host.decline() == nil)
    host = try waiting(preauthorized: true)
    #expect(host.isApproved && host.decline() == nil)
    try host.beginStreaming(now: at(2))
    #expect(host.stop() == .closed && host.state == .stopped && !host.keepsRegisteredWaiting)
    #expect(host.stop() == nil && host.setScreenLocked(true) == nil && host.state == .stopped)
    #expect(throws: HostErrorCode.closed) { try host.claim(tokenData, now: at(3)) }
    #expect(throws: HostErrorCode.closed) { try host.issueGrant(token: tokenData, lifetimeSeconds: 30, preauthorized: true, now: at(3)) }
}

@Test func sessionScreenLockAnswersBusyAndRecovers() throws {
    var host = try waiting(preauthorized: true)
    try host.beginStreaming(now: at(2))
    let streamingCode = host.setScreenLocked(true)
    #expect(streamingCode == .capture && host.state == .lockedBusy && host.keepsRegisteredWaiting)
    #expect(host.setScreenLocked(true) == nil && host.evaluate(now: at(500)) == nil)
    #expect(throws: HostErrorCode.busy) { try host.claim(tokenData, now: at(3)) }
    #expect(throws: HostErrorCode.busy) { try host.issueGrant(token: tokenData, lifetimeSeconds: 30, preauthorized: true, now: at(3)) }
    host.clientDisconnected()
    #expect(host.state == .lockedBusy)

    #expect(host.setScreenLocked(false) == nil && host.state == .idle)
    #expect(throws: HostErrorCode.auth) { try host.claim(tokenData, now: at(4)) } // the old token stays spent
    let fresh = Data(repeating: 0x77, count: 32)
    try host.issueGrant(token: fresh, lifetimeSeconds: 30, preauthorized: true, now: at(5))
    _ = host.setScreenLocked(true)
    #expect(throws: HostErrorCode.busy) { try host.claim(fresh, now: at(6)) } // busy does not burn a live token
    _ = host.setScreenLocked(false)
    try host.claim(fresh, now: at(7))
    try host.beginStreaming(now: at(8))
    #expect(host.state == .streaming)

    var pending = try waiting()
    let pendingCode = pending.setScreenLocked(true)
    #expect(pendingCode == .busy && HostSessionStateMachine(screenLocked: true).state == .lockedBusy)
    // The Mac viewer must keep retrying on both codes in the phase it sees them.
    #expect(NativeRecoveryPolicy.shouldRetryHostError(phaseIsApproval: false, hasRecoveryDevice: true, code: try #require(streamingCode).rawValue))
    #expect(NativeRecoveryPolicy.shouldRetryHostError(phaseIsApproval: true, hasRecoveryDevice: true, code: try #require(pendingCode).rawValue))
}

// MARK: OS adapters

private final class FakePower: MacHostPowerSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    var calls: [String] { lock.withLock { log } }
    func createSleepAssertion(reason: String) -> IOPMAssertionID? { lock.withLock { log.append("create") }; return 7 }
    func releaseSleepAssertion(_ id: IOPMAssertionID) { lock.withLock { log.append("release \(id)") } }
    func sessionDictionary() -> [String: Any]? { lock.withLock { log.append("session") }; return nil }
}

@Test func powerMonitorIsInertAndBalanced() {
    let system = FakePower()
    var monitor: MacHostPowerMonitor? = MacHostPowerMonitor(system: system)
    #expect(system.calls.isEmpty)
    monitor?.setKeepAwake(true); monitor?.setKeepAwake(true)
    monitor?.setKeepAwake(false); monitor?.setKeepAwake(false)
    #expect(system.calls == ["create", "release 7"])
    monitor?.setKeepAwake(true); monitor = nil
    #expect(system.calls == ["create", "release 7", "create", "release 7"])
    #expect(MacHostPowerMonitor(system: system).isScreenLocked())

    #expect(!MacHostPowerMonitor.isLocked([:]) && !MacHostPowerMonitor.isLocked(["kCGSSessionOnConsoleKey": true]))
    for locked in [["CGSSessionScreenIsLocked": true], ["CGSSessionScreenIsLocked": 1], ["CGSSessionScreenIsLocked": "?"],
                   ["kCGSSessionOnConsoleKey": false]] as [[String: Any]] {
        #expect(MacHostPowerMonitor.isLocked(locked), "\(locked)")
    }
}

private final class FakePoster: MacHostInputPosting, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [HostInputEffect] = [], failures = 0
    let trusted: Bool
    init(trusted: Bool = true) { self.trusted = trusted }
    var effects: [HostInputEffect] { lock.withLock { log } }
    func failNext(_ count: Int) { lock.withLock { failures = count } }
    func isTrusted() -> Bool { trusted }
    func post(_ effect: HostInputEffect) -> Bool {
        lock.withLock {
            if failures > 0 { failures -= 1; return false }
            log.append(effect); return true
        }
    }
}
private func up(_ code: UInt16) -> HostInputEffect { HostInputEffect(.key(code: code, down: false, isRepeat: false)) }

@Test func inputSinkPreflightsAndAlwaysReleases() throws {
    let bounds = try HostDisplayBounds(x: 0, y: 0, width: 100, height: 100)
    let untrusted = FakePoster(trusted: false)
    #expect(throws: HostErrorCode.input) { try MacHostInputSink(poster: untrusted).start(bounds: bounds) }

    let poster = FakePoster()
    var sink: MacHostInputSink? = MacHostInputSink(poster: poster)
    #expect(throws: HostErrorCode.closed) { try sink?.accept(key(0, down: true)) }
    #expect(poster.effects.isEmpty)
    try sink?.start(bounds: bounds)
    #expect(throws: HostErrorCode.busy) { try sink?.start(bounds: bounds) }
    try sink?.accept(key(0, down: true))
    poster.failNext(2) // macOS refuses twice, then lets go
    #expect(sink?.stop() == true && poster.effects.last == up(0) && poster.effects.count == 2)
    #expect(sink?.stop() == true && poster.effects.count == 2)
    #expect(throws: HostErrorCode.closed) { try sink?.accept(key(0, down: true)) }

    try sink?.start(bounds: bounds)
    try sink?.accept(key(1, down: true))
    poster.failNext(1)
    #expect(throws: HostErrorCode.input) { try sink?.accept(key(2, down: true)) }
    #expect(poster.effects.last == up(1)) // key 2 never went down, so it is not released
    #expect(throws: HostErrorCode.closed) { try sink?.accept(.heartbeat) }

    try sink?.start(bounds: bounds)
    try sink?.accept(key(3, down: true))
    sink = nil
    #expect(poster.effects.last == up(3))
}

@Test func inputSinkNoticesRevokedAccessibility() throws {
    let bounds = try HostDisplayBounds(x: 0, y: 0, width: 100, height: 100)
    // Input, an idle heartbeat and an explicit release all notice it.
    for packet in [HostClientPacket.text("a"), .heartbeat, .releaseAll] {
        let poster = FakePoster(), permitted = Mutex(true)
        let sink = MacHostInputSink(poster: poster, accessibilityCheck: { permitted.withLock { $0 } })
        try sink.start(bounds: bounds)
        try sink.accept(key(0, down: true))
        permitted.withLock { $0 = false }
        #expect(throws: HostErrorCode.input) { try sink.accept(packet) }
        #expect(poster.effects.count == 2 && poster.effects.last == up(0))
        #expect(throws: HostErrorCode.closed) { try sink.accept(.heartbeat) }
        #expect(throws: HostErrorCode.input) { try sink.start(bounds: bounds) }
    }
}

@Test func inputEventsCarryTheViewersStateWithoutPosting() throws {
    let point = HostPoint(x: 12, y: 34)
    let shifted = try #require(LiveMacHostInputPoster.events(for: HostInputEffect(.key(code: 0, down: true, isRepeat: true), modifiers: .shift))?.first)
    #expect(shifted.type == .keyDown && shifted.getIntegerValueField(.keyboardEventKeycode) == 0)
    #expect(shifted.getIntegerValueField(.keyboardEventAutorepeat) == 1)
    #expect(shifted.flags.contains(.maskShift) && !shifted.flags.contains(.maskCommand))
    let drag = try #require(LiveMacHostInputPoster.events(for: HostInputEffect(.drag(.right, point)))?.first)
    #expect(drag.type == .rightMouseDragged && drag.location == CGPoint(x: 12, y: 34))
    let text = try #require(LiveMacHostInputPoster.events(for: HostInputEffect(.text("한🙂"))))
    #expect(text.map(\.type) == [.keyDown, .keyUp])
    var units = [UniChar](repeating: 0, count: 8), count = 0
    text[0].keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &count, unicodeString: &units)
    #expect(Array(units.prefix(count)) == Array("한🙂".utf16))
}

private final class Samples: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Result<MacHostEncodedSample, NativeFailure>] = []
    func append(_ value: Result<MacHostEncodedSample, NativeFailure>) { lock.withLock { storage.append(value) } }
    func all() throws -> [MacHostEncodedSample] { try lock.withLock { try storage.map { try $0.get() } } }
}
private func pixels(_ shade: UInt8, width: Int = 320, height: Int = 240) throws -> CVPixelBuffer {
    var created: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary
    #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes, &created) == kCVReturnSuccess)
    let buffer = try #require(created)
    CVPixelBufferLockBaseAddress(buffer, []); defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let base = try #require(CVPixelBufferGetBaseAddress(buffer))
    memset(base, Int32(shade), CVPixelBufferGetDataSize(buffer))
    return buffer
}

/// Software encoding of generated pixels: a codec fixture, not a product fallback.
@Test func encoderProducesPacketsTheViewerAccepts() throws {
    let encoder = MacHostMediaEncoder(specification: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: false])
    #expect(!encoder.isRunning)
    #expect(throws: NativeFailure.state) { try encoder.encode(pixels(0), captureMicroseconds: 1) }
    let samples = Samples(), video = VideoConfiguration(width: 320, height: 240, fps: 30, bitrate: 1_000_000)
    try encoder.start(video) { samples.append($0) }
    #expect(throws: NativeFailure.state) { try encoder.start(video) { _ in } }
    #expect(throws: NativeFailure.malformed) { try encoder.encode(pixels(0, width: 64, height: 64), captureMicroseconds: 1) }
    for index in 0..<4 {
        try encoder.encode(pixels(UInt8(40 * index)), captureMicroseconds: UInt64(index + 1) * 33_333, forceIDR: index == 2)
        try encoder.drain()
    }
    #expect(throws: NativeFailure.malformed) { try encoder.encode(pixels(0), captureMicroseconds: 33_333) } // time went back
    encoder.stop(); encoder.stop()
    #expect(!encoder.isRunning)

    let encoded = try samples.all()
    #expect(encoded.map(\.frame.isIDR) == [true, false, true, false])
    #expect(encoded.map(\.captureMicroseconds) == [33_333, 66_666, 99_999, 133_332])
    var builder = HostVideoFrameBuilder(), receiver = ReceiveState()
    _ = try receiver.accept(HostReadyOffer(video: video, for: hello()).packet())
    for sample in encoded { #expect(try receiver.accept(builder.packet(sample.frame, captureMicroseconds: sample.captureMicroseconds)) != nil) }
    #expect(receiver.sequence == 4)
}
