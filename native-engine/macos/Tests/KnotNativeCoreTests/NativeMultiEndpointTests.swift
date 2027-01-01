// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
@testable import KnotNativeCore
@testable import KnotNativePreview

private func multiEndpointInvitation(address: String, pinByte: UInt8 = 0xaa, tokenByte: UInt8 = 0x11) throws -> Invitation {
    let pin = String(repeating: String(format: "%02x", pinByte), count: 32)
    let token = Invitation.encodeBase64URL(Data(repeating: tokenByte, count: 32))
    let json = try JSONSerialization.data(
        withJSONObject: ["v": 1, "address": address, "port": 48631, "certificateSHA256": pin, "token": token],
        options: [.sortedKeys]
    )
    return try Invitation("knot-native:v1:" + Invitation.encodeBase64URL(json))
}

private final class RouteProbeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var attemptedAddresses: [String] = []
    private let handler: @Sendable (SavedNativeDevice) throws -> Invitation

    init(_ handler: @escaping @Sendable (SavedNativeDevice) throws -> Invitation) {
        self.handler = handler
    }

    var addresses: [String] { lock.withLock { attemptedAddresses } }

    func makeClient(_ device: SavedNativeDevice) -> any NativeTrustedConnecting {
        ProbeClient(device: device, recorder: self)
    }

    fileprivate func connect(_ device: SavedNativeDevice) throws -> Invitation {
        lock.withLock { attemptedAddresses.append(device.address) }
        return try handler(device)
    }

    private final class ProbeClient: NativeTrustedConnecting, @unchecked Sendable {
        let device: SavedNativeDevice
        let recorder: RouteProbeRecorder
        init(device: SavedNativeDevice, recorder: RouteProbeRecorder) {
            self.device = device
            self.recorder = recorder
        }
        func connect(revoke: Bool) async throws -> Invitation? {
            if revoke { return nil }
            return try recorder.connect(device)
        }
        func close() {}
    }
}

private final class HoldOpenChannel: NativeChannel, @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    func start() async throws {}
    func send(_ packet: Packet) async throws {}
    func readExactly(_ count: Int, timeout: Duration) async throws -> Data {
        while true {
            if lock.withLock({ closed }) { throw NativeFailure.transport }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    func close() { lock.withLock { closed = true } }
}

private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

@Test func hostCapabilitiesReadyNegotiationAndStrictValidation() throws {
    #expect(HostCapabilities.wireVersion == 1)

    let invite = try multiEndpointInvitation(address: "192.168.50.24")
    let legacyHello = try invite.hello()
    let legacyHelloJson = try StrictJSON.object(legacyHello.payload, keys: ["v", "token", "name", "filesVersion"], limit: 4096)
    #expect(legacyHelloJson["capabilitiesVersion"] == nil)

    let optedHello = try invite.hello(name: "Mac viewer", videoControlVersion: 1, capabilitiesVersion: 1)
    let optedHelloJson = try StrictJSON.object(
        optedHello.payload,
        keys: ["v", "token", "name", "filesVersion", "videoControlVersion", "capabilitiesVersion"],
        limit: 4096
    )
    #expect(try optedHelloJson.integer("capabilitiesVersion") == 1)
    #expect(throws: NativeFailure.unsupported) { try invite.hello(capabilitiesVersion: 2) }

    let baseReady = #"{"v":1,"codec":"h264-annexb","width":1920,"height":1080,"fps":60,"bitrate":20000000,"hardwareEncoder":true}"#
    let legacy = try Ready(Data(baseReady.utf8))
    #expect(legacy.hostCapabilities == nil && legacy.capabilitiesVersion == 0)

    let winReadyBytes = Data(#"{"v":1,"codec":"h264-annexb","width":1920,"height":1080,"fps":60,"bitrate":20000000,"hardwareEncoder":true,"capabilitiesVersion":1,"hostOS":"windows","hostCodecs":"h264","pointerModes":"absolute"}"#.utf8)
    let winReady = try Ready(winReadyBytes)
    #expect(winReady.capabilitiesVersion == 1)
    #expect(winReady.hostCapabilities == (try HostCapabilities(hostOS: .windows, codecs: [.h264], pointerModes: [.absolute])))

    let macReadyBytes = Data(#"{"v":1,"codec":"h264-annexb","width":2560,"height":1440,"fps":60,"bitrate":25000000,"hardwareEncoder":true,"capabilitiesVersion":1,"hostOS":"macos","hostCodecs":"h264,hevc","pointerModes":"absolute,relative,touch"}"#.utf8)
    let macReady = try Ready(macReadyBytes)
    #expect(macReady.hostCapabilities?.hostOS == .macos)
    #expect(macReady.hostCapabilities?.codecs == [.h264, .hevc])
    #expect(macReady.hostCapabilities?.pointerModes == [.absolute, .relative, .touch])

    // Unsolicited capabilities fail closed when viewer did not opt in.
    var legacyReceiver = ReceiveState(videoControlVersion: 1)
    #expect(throws: NativeFailure.state) {
        _ = try legacyReceiver.accept(Packet(kind: .ready, payload: winReadyBytes))
    }

    // Opted-in viewer accepts both capability-bearing and legacy Ready packets.
    var capReceiver = ReceiveState(videoControlVersion: 1, capabilitiesVersion: 1)
    _ = try capReceiver.accept(Packet(kind: .ready, payload: winReadyBytes))
    #expect(capReceiver.ready?.hostCapabilities?.hostOS == .windows)

    var capReceiverLegacyHost = ReceiveState(videoControlVersion: 1, capabilitiesVersion: 1)
    _ = try capReceiverLegacyHost.accept(Packet(kind: .ready, payload: Data(baseReady.utf8)))
    #expect(capReceiverLegacyHost.ready?.hostCapabilities == nil)

    // Partial, unknown, duplicate, and unsupported capability fields fail closed.
    let invalidPayloads = [
        #"{"v":1,"codec":"h264-annexb","width":1920,"height":1080,"fps":60,"bitrate":20000000,"hardwareEncoder":true,"capabilitiesVersion":1,"hostOS":"windows"}"#,
        #"{"v":1,"codec":"h264-annexb","width":1920,"height":1080,"fps":60,"bitrate":20000000,"hardwareEncoder":true,"capabilitiesVersion":2,"hostOS":"windows","hostCodecs":"h264","pointerModes":"absolute"}"#,
        #"{"v":1,"codec":"h264-annexb","width":1920,"height":1080,"fps":60,"bitrate":20000000,"hardwareEncoder":true,"capabilitiesVersion":1,"hostOS":"linux","hostCodecs":"h264","pointerModes":"absolute"}"#,
        #"{"v":1,"codec":"h264-annexb","width":1920,"height":1080,"fps":60,"bitrate":20000000,"hardwareEncoder":true,"capabilitiesVersion":1,"hostOS":"windows","hostCodecs":"h264,h264","pointerModes":"absolute"}"#,
        #"{"v":1,"codec":"h264-annexb","width":1920,"height":1080,"fps":60,"bitrate":20000000,"hardwareEncoder":true,"capabilitiesVersion":1,"hostOS":"windows","hostCodecs":"vp9","pointerModes":"absolute"}"#,
        #"{"v":1,"codec":"h264-annexb","width":1920,"height":1080,"fps":60,"bitrate":20000000,"hardwareEncoder":true,"capabilitiesVersion":1,"hostOS":"windows","hostCodecs":"h264","pointerModes":""}"#
    ]
    for payload in invalidPayloads {
        #expect(throws: (any Error).self) { _ = try Ready(Data(payload.utf8)) }
    }
}

@Test func endpointRoutePlannerNormalizationAndCap() throws {
    #expect(EndpointRoutePlanner.maximumAddresses == 4)

    let normalized = try EndpointRoutePlanner.normalize(
        primary: "100.64.1.10",
        recent: ["192.168.50.24", "100.64.1.10", "10.0.0.5", "172.16.0.9", "192.168.1.99"]
    )
    #expect(normalized == ["100.64.1.10", "192.168.50.24", "10.0.0.5", "172.16.0.9"])

    let promoted = try EndpointRoutePlanner.recordAuthenticated(
        newPrimary: "192.168.50.88",
        existing: normalized
    )
    #expect(promoted == ["192.168.50.88", "100.64.1.10", "192.168.50.24", "10.0.0.5"])

    let probes = EndpointRoutePlanner.probeCandidates(
        primary: "192.168.50.24",
        recent: ["192.168.50.24", "10.0.0.5", "100.64.1.10"],
        memoryOverride: "100.64.1.10"
    )
    #expect(probes == ["100.64.1.10", "192.168.50.24", "10.0.0.5"])

    #expect(throws: NativeFailure.malformed) {
        _ = try EndpointRoutePlanner.normalize(primary: "8.8.8.8", recent: [])
    }
    #expect(throws: NativeFailure.malformed) {
        _ = try EndpointRoutePlanner.normalize(primary: "192.168.50.24", recent: ["127.0.0.1"])
    }
}

@Test func savedNativeDeviceLegacyDecodeAndMultiAddressRoundTrip() throws {
    let base = try NativeTrustedClient.newDevice(
        invitation: try multiEndpointInvitation(address: "192.168.50.24"),
        name: "Desk PC"
    )
    // Single-address encoding omits recentAddresses to preserve v2 Keychain layout.
    let singleJson = try JSONEncoder().encode(base)
    let singleObj = try #require(JSONSerialization.jsonObject(with: singleJson) as? [String: Any])
    #expect(singleObj["recentAddresses"] == nil)

    let decodedLegacy = try JSONDecoder().decode(SavedNativeDevice.self, from: singleJson).validated()
    #expect(decodedLegacy == base)
    #expect(decodedLegacy.recentAddresses == ["192.168.50.24"])

    // Learning a second authenticated route preserves history and round-trips cleanly.
    let tailscale = try base.atAuthenticatedEndpoint(
        try multiEndpointInvitation(address: "100.64.8.12", pinByte: 0xaa)
    )
    #expect(tailscale.address == "100.64.8.12")
    #expect(tailscale.recentAddresses == ["100.64.8.12", "192.168.50.24"])
    #expect(tailscale.hasSameCredential(as: base))

    let multiJson = try JSONEncoder().encode(tailscale)
    let decodedMulti = try JSONDecoder().decode(SavedNativeDevice.self, from: multiJson).validated()
    #expect(decodedMulti == tailscale)

    // Corrupted recentAddresses (public IP or wrong primary) fails validation.
    var badObj = try #require(JSONSerialization.jsonObject(with: multiJson) as? [String: Any])
    badObj["recentAddresses"] = ["100.64.8.12", "8.8.8.8"]
    let badBytes = try JSONSerialization.data(withJSONObject: badObj)
    #expect(throws: NativeFailure.malformed) {
        _ = try JSONDecoder().decode(SavedNativeDevice.self, from: badBytes).validated()
    }
}

@Test @MainActor func sessionModelMultiAddressFallbackSucceedsOnSecondRouteAndCachesWinner() async throws {
    let base = try NativeTrustedClient.newDevice(
        invitation: try multiEndpointInvitation(address: "192.168.50.24", pinByte: 0xbb),
        name: "Work PC"
    )
    let multi = try base.atAuthenticatedEndpoint(
        try multiEndpointInvitation(address: "100.64.12.34", pinByte: 0xbb)
    )
    // Primary stored address is 100.64.12.34, fallback is 192.168.50.24.
    let lanInvite = try multiEndpointInvitation(address: "192.168.50.24", pinByte: 0xbb, tokenByte: 0x44)
    let recorder = RouteProbeRecorder { candidate in
        if candidate.address == "100.64.12.34" { throw NativeFailure.transport }
        return lanInvite
    }
    let model = SessionModel(
        makeChannel: { _ in HoldOpenChannel() },
        makeTrustedClient: { device, _ in recorder.makeClient(device) },
        initialSavedDevices: [multi]
    )
    defer { model.disconnect() }

    model.connectSaved(multi.id)
    #expect(await waitUntil { model.phase == .approval })
    #expect(recorder.addresses == ["100.64.12.34", "192.168.50.24"])
    #expect(model.lastAuthenticatedEndpoints[multi.id]?.address == "192.168.50.24")
}

@Test @MainActor func sessionModelMultiAddressFallbackStopsImmediatelyOnPinMismatchAndTrust() async throws {
    for terminalError in [NativeFailure.certificatePinMismatch, NativeFailure.trust] {
        let base = try NativeTrustedClient.newDevice(
            invitation: try multiEndpointInvitation(address: "192.168.50.24", pinByte: 0xcc),
            name: "Studio PC"
        )
        let multi = try base.atAuthenticatedEndpoint(
            try multiEndpointInvitation(address: "100.64.12.34", pinByte: 0xcc)
        )
        let recorder = RouteProbeRecorder { _ in throw terminalError }
        let model = SessionModel(
            makeChannel: { _ in HoldOpenChannel() },
            makeTrustedClient: { device, _ in recorder.makeClient(device) },
            initialSavedDevices: [multi]
        )
        defer { model.disconnect() }

        model.connectSaved(multi.id)
        #expect(await waitUntil { model.phase == .failed })
        // Fail-closed security invariant: never probe secondary address after pin/trust error.
        #expect(recorder.addresses == ["100.64.12.34"])
    }
}
