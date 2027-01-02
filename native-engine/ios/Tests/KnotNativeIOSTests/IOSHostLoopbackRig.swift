// SPDX-License-Identifier: GPL-3.0-only
import CoreVideo
import CryptoKit
import Foundation
import KnotNativeCore
import Network
import Security
import Testing
import VideoToolbox
@testable import KnotNativeIOS
@testable import KnotNativePreview

// The shipping iOS viewer and the shipping Mac host in one process, over real UDP, TCP,
// SPAKE2, TLS and H.264 on loopback. Only the edges of the machine are stand-ins: the
// Keychain, screen capture, input posting and the power state. Nothing here reads,
// writes or asks for anything of the user's.

final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func update(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}

func eventually(_ what: Comment, isolation: isolated (any Actor)? = #isolation, _ condition: () throws -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(15)
    while try !condition() {
        try #require(ContinuousClock.now < deadline, what)
        try await Task.sleep(for: .milliseconds(5))
    }
}

// MARK: The Mac's edges

private final class MemoryDevices: MacHostTrustedDeviceStore {
    let saved = Box<[MacHostTrustedDevice]>([])
    func load() throws -> [MacHostTrustedDevice] { saved.value }
    func save(_ devices: [MacHostTrustedDevice]) throws { saved.update { $0 = devices } }
}
/// A screen that changes its shade 30 times a second.
private final class MovingCapture: MacHostFrameCapturing {
    private let timer = Box<(any DispatchSourceTimer)?>(nil)
    func start(_ video: VideoConfiguration, onFrame: @escaping @Sendable (MacHostCapturedFrame) -> Void,
               onEnd: @escaping @Sendable () -> Void) async throws(HostErrorCode) -> MacHostCaptureSource {
        guard let bounds = try? HostDisplayBounds(x: 0, y: 0, width: 1000, height: 1000) else { throw .capture }
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "ios-loopback.screen")), count = Box(0)
        source.schedule(deadline: .now(), repeating: 1.0 / 30)
        source.setEventHandler {
            count.update { $0 += 1 }
            guard let pixels = Self.pixels(video, shade: Int32(count.value * 5 % 256)) else { return }
            onFrame(MacHostCapturedFrame(pixels: pixels, captureMicroseconds: DispatchTime.now().uptimeNanoseconds / 1000))
        }
        timer.update { $0 = source }
        source.resume()
        return MacHostCaptureSource(video: video, bounds: bounds)
    }
    func stop() { timer.update { $0?.cancel(); $0 = nil } }

    private static func pixels(_ video: VideoConfiguration, shade: Int32) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary
        guard CVPixelBufferCreate(nil, video.width, video.height, kCVPixelFormatType_32BGRA, attributes, &made) == kCVReturnSuccess,
              let made else { return nil }
        CVPixelBufferLockBaseAddress(made, []); defer { CVPixelBufferUnlockBaseAddress(made, []) }
        if let bytes = CVPixelBufferGetBaseAddress(made) { memset(bytes, shade, CVPixelBufferGetDataSize(made)) }
        return made
    }
}
/// The real encoder in software, because CI machines have no hardware one.
private final class SoftwareEncoder: MacHostVideoEncoding {
    private let encoder = MacHostMediaEncoder(specification: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: false])
    func start(_ video: VideoConfiguration, onSample: @escaping @Sendable (Result<MacHostEncodedSample, NativeFailure>) -> Void) throws {
        try encoder.start(video, onSample: onSample)
    }
    func encode(_ pixels: CVPixelBuffer, captureMicroseconds: UInt64, forceIDR: Bool) throws {
        try encoder.encode(pixels, captureMicroseconds: captureMicroseconds, forceIDR: forceIDR)
        try encoder.drain()
    }
    func drain() throws { try encoder.drain() }
    func stop() { encoder.stop() }
}
private final class RecordedInput: MacHostInputPosting {
    let actions = Box<[HostInputEffect.Action]>([])
    func isTrusted() -> Bool { true }
    func post(_ effect: HostInputEffect) -> Bool { actions.update { $0.append(effect.action) }; return true }
}
private final class LoginSession: MacHostPowerObserving {
    let locked = Box(false)
    func setKeepAwake(_ active: Bool) -> Bool { true }
    func isScreenLocked() -> Bool { locked.value }
}

// MARK: The iPhone's edges

/// One item in memory, with the rules of the real Keychain.
final class MemoryKeychain: IOSKeychainAccess {
    let item = Box<Data?>(nil), calls = Box(0)
    /// What the next reads or writes answer instead of working.
    let readFailure = Box<OSStatus?>(nil), writeFailure = Box<OSStatus?>(nil)
    func copy(_ query: [String: Any]) -> (OSStatus, Data?) {
        calls.update { $0 += 1 }
        if let status = readFailure.value { return (status, nil) }
        return item.value.map { (errSecSuccess, $0) } ?? (errSecItemNotFound, nil)
    }
    func add(_ attributes: [String: Any]) -> OSStatus {
        #expect(attributes[kSecAttrSynchronizable as String] == nil)
        #expect(attributes[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        return item.value == nil ? write(attributes) : errSecDuplicateItem
    }
    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus {
        item.value == nil ? errSecItemNotFound : write(attributes)
    }
    private func write(_ attributes: [String: Any]) -> OSStatus {
        calls.update { $0 += 1 }
        if let status = writeFailure.value { return status }
        item.update { $0 = attributes[kSecValueData as String] as? Data }
        return errSecSuccess
    }
}

// MARK: Both together

let hostAddress = "192.168.50.24", viewerName = "시험 iPad"

/// One sharing Mac on free loopback ports, and what an iPad needs to reach it. The wire
/// only ever names `hostAddress`, as the shipping parsers demand.
final class LoopbackRig: Sendable {
    private static let identity = Result { try MacHostIdentity.make() }
    private static let video = VideoConfiguration(width: 320, height: 240, fps: 30, bitrate: 1_000_000)

    let stack: MacHostStack
    let pin: String
    let keychain = MemoryKeychain()
    let events: Box<[MacHostSharingEvent]>
    /// Connections the viewer opened, by what they were for.
    let opened = Box<[String]>([])
    /// Set while the viewer watches the network.
    let path = Box<IOSViewerEnvironment.PathReport?>(nil)
    private let devices = MemoryDevices(), input = RecordedInput(), login = LoginSession()

    init() async throws {
        let identity = try Self.identity.get(), events = Box<[MacHostSharingEvent]>([]), input = input, login = login
        stack = try MacHostStack(
            identity: identity, devices: MacHostTrustedDevices(store: devices), hostName: "서재 Mac",
            network: .init(bindAddress: .loopback, enrollmentPort: 0, discoveryPort: 0, trustedPort: 0, allowLoopback: true, advertisedAddress: hostAddress),
            isLocked: { login.isScreenLocked() },
            makeServer: { sink in
                try MacHostServer(
                    identity: identity.identity, certificateSHA256: identity.certificateSHA256, video: Self.video,
                    bindAddress: .loopback, port: 0, allowLoopback: true, input: MacHostInputSink(poster: input), power: login,
                    makeCapture: { MovingCapture() }, makeEncoder: { SoftwareEncoder() }, onEvent: sink)
            }, onEvent: { event in events.update { $0.append(event) } })
        pin = identity.certificateSHA256; self.events = events
        try await stack.start()
    }
    deinit { stack.stop() }

    // The viewer's side.

    /// The shipping number client, aimed at this host's ports.
    var enrollment: IOSEnrollmentClient {
        let ports = stack.ports
        return IOSEnrollmentClient(network: .init(enrollmentPort: ports.enrollment, discoveryPort: ports.discovery,
                                                  allowLoopback: true, advertisedAddress: hostAddress))
    }
    func trustedClient(_ host: IOSSavedHost) throws -> IOSTrustedClient {
        let port = stack.ports.trusted
        return try IOSTrustedClient(host: host, viewerName: viewerName) { [opened] address, pin in
            opened.update { $0.append("trusted " + address) }
            return IOSPinnedTLSChannel(endpoint: Self.loopback(port), pin: pin)
        }
    }
    /// The product's environment. Only addresses, the Keychain and the clock differ.
    var environment: IOSViewerEnvironment {
        IOSViewerEnvironment(
            store: IOSTrustedStore(access: keychain),
            discover: { [self] in opened.update { $0.append("discovery") }; return try await enrollment.discover(address: $0) },
            enroll: { [self] in opened.update { $0.append("enrollment") }; return try await enrollment.enroll($0, viewerName: $1) },
            makeChannel: { [self] in
                #expect($0.address == hostAddress && $0.port == stack.ports.media)
                opened.update { $0.append("media") }
                return IOSPinnedTLSChannel(endpoint: Self.loopback($0.port), pin: $0.certificateSHA256)
            },
            connectTrusted: { [self] host, _ in try await trustedClient(host).connect() },
            registerTrusted: { [self] host, _, token in try await trustedClient(host).register(token: token) },
            revokeTrusted: { [self] host, _ in try await trustedClient(host).revoke() },
            observePath: { [path] report in path.update { $0 = report }; report(IOSNetworkPath()); return { path.update { $0 = nil } } },
            sleep: { _ in try await Task.sleep(for: .milliseconds(100)) })
    }
    private static func loopback(_ port: UInt16) -> NWEndpoint { .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!) }

    // The Mac's side.

    var registered: [MacHostTrustedDevice] { devices.saved.value }
    var actions: [HostInputEffect.Action] { input.actions.value }
    func forgetActions() { input.actions.update { $0 = [] } }
    var approvals: [MacHostServer.ApprovalRequest] {
        events.value.compactMap { if case .media(.approvalRequested(let request)) = $0 { request } else { nil } }
    }
    var viewersEnded: Int { events.value.count { if case .media(.viewerEnded) = $0 { true } else { false } } }
    func lock(_ locked: Bool) { login.locked.update { $0 = locked }; stack.setScreenLocked(locked) }

    /// What the trusted port answers to a correct proof, word for word.
    func trustedAnswer(_ device: MacHostTrustedDevice) async throws -> String {
        let channel = IOSPinnedTLSChannel(endpoint: Self.loopback(stack.ports.trusted), pin: pin)
        defer { channel.close() }
        func ask(_ fields: [String: String]) async throws -> Data {
            try await channel.send(Packet(kind: .hello, payload: JSONSerialization.data(withJSONObject: fields)))
            let header = try await channel.readExactly(5, timeout: .seconds(8))
            return try await channel.readExactly(Int(header.readBE(UInt32.self, at: 1)), timeout: .seconds(8))
        }
        try await channel.start()
        let challenge = try await ask(["op": "connect", "id": device.id, "name": viewerName, "value": "", "key": ""])
        let nonce = try StrictJSON.object(challenge, keys: ["nonce"], limit: 4096).string("nonce")
        let proof = HMAC<SHA256>.authenticationCode(
            for: IOSTrustedClient.transcript(operation: "connect", hostID: device.id, nonce: nonce, viewerName: viewerName, pin: pin),
            using: SymmetricKey(data: device.secret))
        return String(decoding: try await ask(["proof": Invitation.encodeBase64URL(Data(proof))]), as: UTF8.self)
    }
}

extension LoopbackRig {
    /// Everything a person does: find the Mac, tap it, type its number, and allow the
    /// viewer on the Mac.
    @MainActor func pair(_ model: IOSViewerModel, remembers: Bool = true) async throws {
        let code = try await stack.startNumber(), asked = approvals.count
        await model.pairing.find()?.value
        let host = try #require(model.pairing.hosts.first)
        #expect(model.pairing.hosts.count == 1 && host.name == "서재 Mac" && host.address == hostAddress && host.slot.count == 16)
        #expect(model.pairing.request == nil) // neither chosen nor numbered yet
        model.pairing.select(host.id)
        model.pairing.code = code.prefix(4) + " " + code.suffix(4)
        model.pairing.remembers = remembers
        model.connectNumber()
        #expect(model.pairing.code.isEmpty && model.phase == .connecting)
        try await eventually("approval: \(model.status)") { model.phase == .approval && approvals.count == asked + 1 }
        #expect(approvals.last?.viewerName == viewerName && model.fingerprint?.replacingOccurrences(of: " ", with: "").lowercased() == String(pin.prefix(16)))
        stack.respondToApproval(try #require(approvals.last).id, allow: true)
        try await eventually("streaming: \(model.status)") { model.phase == .streaming }
    }
    /// A viewer that is streaming from a Mac it is registered with.
    @MainActor func pairedAndSaved() async throws -> (model: IOSViewerModel, host: IOSSavedHost) {
        let model = IOSViewerModel(viewerName: viewerName, environment: environment)
        model.handleScenePhase(.active)
        try await pair(model)
        try await eventually("registered: \(model.notice ?? "-")") { !model.savedHosts.isEmpty }
        return (model, try #require(model.savedHosts.first))
    }
}
