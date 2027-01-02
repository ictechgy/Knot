// SPDX-License-Identifier: GPL-3.0-only
import CoreVideo
import CryptoKit
import Foundation
import KnotNativeApple
import KnotNativeCore
import Network
import Security
import Testing
@testable import KnotNativeHost
@testable import KnotNativePreview

// The shipping viewer clients talk to the real host servers over loopback. Every
// identity lives in memory and the Keychain, capture, input, power and permission
// seams are stand-ins, so no test reads, writes or asks for anything of the user's.

private final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func update(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}

private func eventually(_ what: Comment, isolation: isolated (any Actor)? = #isolation, _ condition: () throws -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while try !condition() {
        try #require(ContinuousClock.now < deadline, what)
        try await Task.sleep(for: .milliseconds(5))
    }
}

private final class MemoryDevices: MacHostTrustedDeviceStore {
    let saved = Box<[MacHostTrustedDevice]>([]), fails = Box(false)
    func load() throws -> [MacHostTrustedDevice] { saved.value }
    func save(_ devices: [MacHostTrustedDevice]) throws {
        if fails.value { throw NativeDeviceKeychainFailure(operation: .update, status: errSecInteractionNotAllowed) }
        saved.update { $0 = devices }
    }
}
private final class IdleCapture: MacHostFrameCapturing {
    func start(_ video: VideoConfiguration, onFrame: @escaping @Sendable (MacHostCapturedFrame) -> Void,
               onEnd: @escaping @Sendable () -> Void) async throws(HostErrorCode) -> MacHostCaptureSource {
        guard let bounds = try? HostDisplayBounds(x: 0, y: 0, width: 1000, height: 1000) else { throw .capture }
        return MacHostCaptureSource(video: video, bounds: bounds)
    }
    func stop() {}
}
private final class IdleEncoder: MacHostVideoEncoding {
    func start(_ video: VideoConfiguration, onSample: @escaping @Sendable (Result<MacHostEncodedSample, NativeFailure>) -> Void) throws {}
    func encode(_ pixels: CVPixelBuffer, captureMicroseconds: UInt64, forceIDR: Bool) throws {}
    func drain() throws {}
    func stop() {}
}
private final class AllowedInput: MacHostInputPosting {
    func isTrusted() -> Bool { true }
    func post(_ effect: HostInputEffect) -> Bool { true }
}
private final class FakePower: MacHostPowerObserving {
    let locked = Box(false)
    func setKeepAwake(_ active: Bool) -> Bool { true }
    func isScreenLocked() -> Bool { locked.value }
}

private let hostAddress = "192.168.50.24"
private let profile = VideoConfiguration(width: 320, height: 240, fps: 30, bitrate: 1_000_000)
private func loopback(_ port: UInt16) -> NWEndpoint { .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!) }

/// The whole host on free loopback ports. Invitations name a private address, as
/// the shipping parser demands; the test routes that address to loopback.
private final class Rig: Sendable {
    static let identity = Result { try MacHostIdentity.make() }
    let stack: MacHostStack
    let ports: MacHostStack.Ports
    let pin: String
    let store = MemoryDevices(), power = FakePower()
    let events: Box<[MacHostSharingEvent]>

    init(network change: (inout MacHostStack.Network) -> Void = { _ in }) async throws {
        let identity = try Self.identity.get(), events = Box<[MacHostSharingEvent]>([]), power = power
        var network = MacHostStack.Network(bindAddress: .loopback, enrollmentPort: 0, discoveryPort: 0, trustedPort: 0,
                                           allowLoopback: true, advertisedAddress: hostAddress)
        change(&network)
        stack = try MacHostStack(
            identity: identity, devices: MacHostTrustedDevices(store: store), hostName: "서재 Mac", network: network,
            isLocked: { power.isScreenLocked() },
            makeServer: { sink in
                try MacHostServer(
                    identity: identity.identity, certificateSHA256: identity.certificateSHA256, video: profile,
                    bindAddress: .loopback, port: 0, allowLoopback: true, input: MacHostInputSink(poster: AllowedInput()), power: power,
                    makeCapture: { IdleCapture() }, makeEncoder: { IdleEncoder() }, onEvent: sink)
            }, onEvent: { event in events.update { $0.append(event) } })
        pin = identity.certificateSHA256; self.events = events
        try await stack.start()
        ports = stack.ports
    }
    deinit { stack.stop() }

    func trustedClient(_ device: SavedNativeDevice, name: String = "거실 Mac") throws -> NativeTrustedClient {
        try NativeTrustedClient(device: device, viewerName: name, channel: TLSChannel(endpoint: loopback(ports.trusted), pin: pin))
    }
    /// Goes through the shipping number client, with real SPAKE2 on both sides.
    func enroll(code: String) async throws -> AuthenticatedEnrollment {
        let slot = try await discoveredSlot(), port = stack.ports.enrollment
        let candidate = try EnrollmentCandidate(address: hostAddress, port: EnrollmentWire.enrollmentPort, slot: slot, name: "서재 Mac")
        return try await EnrollmentClient(candidate: candidate, password: EnrollmentWire.password(code), makeSocket: {
            try EnrollmentTCPSocket(candidate: $0, endpoint: loopback(port))
        }).authenticate(name: "거실 Mac")
    }
    func discoveredSlot() async throws -> Data {
        let nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let reply = try await datagram(EnrollmentWire.discoveryQuery(nonce: nonce), port: stack.ports.discovery)
        let candidate = try EnrollmentWire.discoveryReply(reply, nonce: nonce, sourceIPv4: hostAddress)
        #expect(candidate.name == "서재 Mac")
        return candidate.slot
    }
    /// Opens the media connection, as a viewer does with its invitation.
    func openMedia(_ invitation: Invitation) async throws -> (channel: TLSChannel, reader: NativePacketReader) {
        #expect(invitation.port == ports.media && invitation.address == hostAddress && invitation.certificateSHA256 == pin)
        let channel = TLSChannel(endpoint: loopback(ports.media), pin: invitation.certificateSHA256)
        try await channel.start()
        try await channel.send(invitation.hello(name: "거실 Mac", capabilitiesVersion: 1))
        return (channel, NativePacketReader(channel: channel, capabilitiesVersion: 1))
    }
    func approve() async throws {
        func request() -> MacHostServer.ApprovalRequest? {
            events.value.compactMap { if case .media(.approvalRequested(let request)) = $0 { request } else { nil } }.last
        }
        try await eventually("approval request") { request() != nil }
        stack.respondToApproval(try #require(request()).id, allow: true)
    }
    /// A viewer that enrolled, was allowed, registered itself and then left.
    func registeredDevice() async throws -> SavedNativeDevice {
        let invitation = try await enroll(code: stack.startNumber()).offer.invitation
        let (channel, reader) = try await openMedia(invitation)
        try await approve()
        try await expectReady(reader)
        let device = try NativeTrustedClient.newDevice(invitation: invitation, name: "서재 Mac")
        try await trustedClient(device).register(invitation: invitation)
        channel.close()
        try await eventually("viewer left") { events.value.last == .media(.viewerEnded(nil)) }
        return device
    }
}

private func expectReady(_ reader: NativePacketReader) async throws {
    while true {
        switch try await reader.next(timeout: .seconds(8)) {
        case .heartbeat: continue
        case .ready(let ready): #expect(ready.width == profile.width); return
        default: throw NativeFailure.state
        }
    }
}

private func datagram(_ query: Data, port: UInt16) async throws -> Data {
    let connection = NWConnection(to: loopback(port), using: .udp), queue = DispatchQueue(label: "knot-native.host-discovery-probe")
    defer { connection.cancel() }
    return try await withCheckedThrowingContinuation { continuation in
        let gate = CompletionGate<Data>(continuation)
        gate.armDeadline(after: 2, on: queue) {}
        connection.receiveMessage { data, _, _, _ in gate.finish(data.map { .success($0) } ?? .failure(NativeFailure.transport)) }
        connection.send(content: query, completion: .contentProcessed { _ in })
        connection.start(queue: queue)
    }
}

/// Sends one raw request to the trusted port and returns the kind and JSON text.
private func rawReply(_ rig: Rig, _ request: [String: Any]) async throws -> String {
    let channel = TLSChannel(endpoint: loopback(rig.ports.trusted), pin: rig.pin)
    defer { channel.close() }
    try await channel.start()
    try await channel.send(Packet(kind: .hello, payload: JSONSerialization.data(withJSONObject: request)))
    let header = try await channel.readExactly(5)
    return "\(header[0]) " + String(decoding: try await channel.readExactly(Int(header.readBE(UInt32.self, at: 1))), as: UTF8.self)
}

// MARK: Identity

private func trust(_ identity: MacHostIdentity) throws -> SecTrust {
    var certificate: SecCertificate?, trust: SecTrust?
    try #require(SecIdentityCopyCertificate(identity.identity, &certificate) == errSecSuccess)
    try #require(SecTrustCreateWithCertificates(try #require(certificate), SecPolicyCreateBasicX509(), &trust) == errSecSuccess)
    return try #require(trust)
}

@Test func macHostIdentitySatisfiesTheViewersTLSPolicyForItsOwnPinOnly() throws {
    let first = try MacHostIdentity.make(), second = try MacHostIdentity.make()
    #expect(first.certificateSHA256 != second.certificateSHA256 && first.certificateSHA256.count == 64)
    #expect(try TLSChannel.evaluate(trust(first), expectedPin: first.certificateSHA256) && first.satisfiesViewerPolicy())
    #expect(try TLSChannel.verificationFailure(trust(first), expectedPin: second.certificateSHA256) == .certificatePinMismatch)
    // Any other name is refused, so the policy above really looked at this one.
    let other = try trust(first)
    #expect(SecTrustSetPolicies(other, SecPolicyCreateSSL(true, "example.com" as CFString)) == errSecSuccess)
    #expect(SecTrustSetAnchorCertificates(other, [try #require((SecTrustCopyCertificateChain(other) as? [SecCertificate])?.first)] as CFArray) == errSecSuccess)
    #expect(!SecTrustEvaluateWithError(other, nil))
}

@Test func macHostIdentityKeepsItsPinAndExpiresWithinAYear() throws {
    let now = Date(), made = try MacHostIdentity.make(now: now), restored = try MacHostIdentity(encoded: made.encoded())
    #expect(restored.certificateSHA256 == made.certificateSHA256 && restored.satisfiesViewerPolicy())
    #expect(made.expiresAt.timeIntervalSince(now) < 365 * 86_400 && MacHostIdentity.validityDays <= 365)
    #expect(!made.needsRenewal(now: now) && made.needsRenewal(now: made.expiresAt.addingTimeInterval(-3_600)))
    let late = try trust(made)
    SecTrustSetVerifyDate(late, made.expiresAt.addingTimeInterval(60) as CFDate)
    #expect(TLSChannel.verificationFailure(late, expectedPin: made.certificateSHA256) == .certificatePolicy)
    #expect(try MacHostIdentity.make(now: now.addingTimeInterval(-400 * 86_400)).satisfiesViewerPolicy() == false)
    #expect(throws: (any Error).self) { _ = try MacHostIdentity(encoded: Data("{}".utf8)) }
    // 2050 is where certificates change their date format.
    let distant = try MacHostIdentity.make(now: Date(timeIntervalSince1970: 2_540_000_000)), later = try trust(distant)
    SecTrustSetVerifyDate(later, Date(timeIntervalSince1970: 2_540_000_000) as CFDate)
    #expect(TLSChannel.evaluate(later, expectedPin: distant.certificateSHA256))
}

/// An in-memory item store behind the same seam the live Keychain uses.
private final class MemoryKeychain: NativeDeviceKeychainAccess, @unchecked Sendable {
    let items = Box<[String: Data]>([:]), interactive = Box<[Bool]>([]), refuses = Box(false)
    private func account(_ query: [String: Any]) -> String {
        #expect(query[kSecAttrService as String] as? String == "io.knot.native-preview.mac-host.file.v1")
        return query[kSecAttrAccount as String] as? String ?? ""
    }
    func copyMatching(_ query: [String: Any]) -> (OSStatus, CFTypeRef?) {
        if refuses.value { return (errSecUserCanceled, nil) }
        return items.value[account(query)].map { (errSecSuccess, $0 as CFData) } ?? (errSecItemNotFound, nil)
    }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        let name = account(query)
        guard items.value[name] != nil else { return errSecItemNotFound }
        items.update { $0[name] = attributes[kSecValueData as String] as? Data }
        return errSecSuccess
    }
    func add(_ attributes: [String: Any]) -> OSStatus {
        items.update { $0[account(attributes)] = attributes[kSecValueData as String] as? Data }
        return errSecSuccess
    }
    func interactionAllowed() -> (OSStatus, Bool) { (errSecSuccess, true) }
    func setInteractionAllowed(_ allowed: Bool) -> OSStatus { interactive.update { $0.append(allowed) }; return errSecSuccess }
}

@Test func macHostKeychainKeepsOneIdentityAndDropsDevicesOnlyWithAnExpiredOne() throws {
    let memory = MemoryKeychain(), keychain = MacHostKeychain(makeAccess: { memory }), now = Date()
    #expect(memory.interactive.value.isEmpty)
    let first = try keychain.prepareIdentity(now: now)
    let device = MacHostTrustedDevice(id: Invitation.encodeBase64URL(Data(repeating: 1, count: 32)), name: "거실 Mac", secret: Data(repeating: 2, count: 32))
    memory.interactive.update { $0 = [] }
    try keychain.save([device])
    #expect(memory.interactive.value == [false, true]) // a background write can never raise a dialog
    let again = try keychain.prepareIdentity(now: now)
    #expect(!first.isReplacement && !again.isReplacement && again.identity.certificateSHA256 == first.identity.certificateSHA256)
    #expect(try keychain.load() == [device] && Set(memory.items.value.keys) == ["identity", "devices"])

    let expired = try MacHostIdentity.make(now: now.addingTimeInterval(-400 * 86_400)).encoded()
    memory.items.update { $0["identity"] = expired }
    let renewed = try keychain.prepareIdentity(now: now)
    #expect(try renewed.isReplacement && renewed.identity.satisfiesViewerPolicy() && keychain.load().isEmpty)
    // Something unreadable is reported, never overwritten.
    memory.items.update { $0["identity"] = Data("?".utf8) }
    #expect(throws: (any Error).self) { _ = try keychain.prepareIdentity(now: now) }
    #expect(memory.items.value["identity"] == Data("?".utf8))
}

// MARK: Number enrollment

@Test func macHostNumberLeadsThroughApprovalToMediaAndRegistration() async throws {
    #expect(MacHostEnrollmentServer.defaultPort == 48632 && MacHostTrustedServer.defaultPort == 48635)
    let rig = try await Rig()
    let code = try await rig.stack.startNumber()
    #expect(code.count == 8 && code.allSatisfy(\.isNumber))
    let enrolled = try await rig.enroll(code: code)
    #expect((1...30_000).contains(enrolled.offer.ttlMilliseconds))
    try await eventually("number ended") { rig.events.value == [.numberEnded(.delivered)] }

    let invitation = enrolled.offer.invitation, device = try NativeTrustedClient.newDevice(invitation: invitation, name: "서재 Mac")
    let (channel, reader) = try await rig.openMedia(invitation)
    // Knowing the number is not enough to register: nobody has allowed it yet.
    await #expect(throws: NativeFailure.trust) { try await rig.trustedClient(device).register(invitation: invitation) }
    try await rig.approve()
    try await expectReady(reader)
    rig.store.fails.update { $0 = true }
    await #expect(throws: NativeFailure.transport) { try await rig.trustedClient(device).register(invitation: invitation) }
    rig.store.fails.update { $0 = false }
    try await rig.trustedClient(device).register(invitation: invitation)
    #expect(rig.stack.registeredCount == 1 && rig.store.saved.value.map(\.id) == [device.id] && rig.store.saved.value.first?.name == "거실 Mac")
    await #expect(throws: NativeFailure.trust) { try await rig.trustedClient(device).register(invitation: invitation) } // once only
    channel.close()
}

@Test func macHostNumberSurvivesWrongGuessesButNotFive() async throws {
    let rig = try await Rig()
    let code = try await rig.stack.startNumber(), wrong = code == "00000000" ? "00000001" : "00000000"
    for _ in 1...4 { await #expect(throws: EnrollmentFailure.authentication) { _ = try await rig.enroll(code: wrong) } }
    _ = try await rig.enroll(code: code)
    try await eventually("number ended") { rig.events.value == [.numberEnded(.delivered)] }

    // A number can be replaced at once, and the old one is worthless.
    rig.events.update { $0 = [] }
    let second = try await Rig(), next = try await second.stack.startNumber(), newest = try await second.stack.startNumber()
    if next != newest { await #expect(throws: EnrollmentFailure.authentication) { _ = try await second.enroll(code: next) } }
    for _ in 1...4 { _ = try? await second.enroll(code: newest == wrong ? "00000002" : wrong) }
    try await eventually("attempts") { second.events.value.contains(.numberEnded(.attemptsExhausted)) }
    await #expect(throws: (any Error).self) { _ = try await second.enroll(code: newest) } // not even discoverable
}

@Test func macHostSlotIsSingleUseAndTimed() throws {
    let skew = Box(Duration.zero), slot = try MacHostEnrollmentSlot(now: { .now + skew.value })
    #expect(throws: MacHostEnrollmentRefusal.expired) { _ = try slot.spend { 1 } } // nobody is authenticating
    try slot.begin()
    #expect(throws: MacHostEnrollmentRefusal.busy) { try slot.begin() }
    #expect(throws: HostErrorCode.busy) { _ = try slot.spend { throw HostErrorCode.busy } as Int }
    #expect(slot.isAvailable) // a host that was busy did not cost the number
    #expect(try slot.spend { 7 } == 7 && !slot.isAvailable)
    #expect(throws: MacHostEnrollmentRefusal.expired) { _ = try slot.spend { 8 } }
    let timed = try MacHostEnrollmentSlot(now: { .now + skew.value })
    try timed.begin()
    skew.update { $0 = .seconds(MacHostEnrollmentSlot.lifetimeSeconds) }
    #expect(throws: MacHostEnrollmentRefusal.expired) { _ = try timed.spend { 1 } }
    #expect(!timed.isAvailable && MacHostEnrollmentSlot.lifetimeSeconds == 120 && MacHostEnrollmentSlot.maximumAttempts == 5)
    // Discovery answers an exact query and nothing else.
    let query = try EnrollmentWire.discoveryQuery(nonce: Data(repeating: 3, count: 16))
    #expect(MacHostDiscoveryResponder.reply(to: query, slot: slot.id, hostName: "Mac") != nil)
    for bad in [query.dropLast(), query + [0], Data(repeating: 0, count: 24)] {
        #expect(MacHostDiscoveryResponder.reply(to: Data(bad), slot: slot.id, hostName: "Mac") == nil)
    }
}

// MARK: Trusted reconnect

@Test func macHostRegisteredViewerReturnsWithoutANumberUntilRevoked() async throws {
    let rig = try await Rig(), device = try await rig.registeredDevice()
    let invitation = try #require(try await rig.trustedClient(device).connect())
    let (channel, reader) = try await rig.openMedia(invitation)
    try await expectReady(reader) // no approval this time
    #expect(rig.events.value.contains(.returning(name: "거실 Mac")))
    await #expect(throws: NativeFailure.transport) { _ = try await rig.trustedClient(device).connect() } // one viewer at a time
    channel.close()
    try await eventually("viewer left") { rig.events.value.last == .media(.viewerEnded(nil)) }

    // Locked: the port stays open and says busy, then works again.
    rig.power.locked.update { $0 = true }
    rig.stack.setScreenLocked(true)
    for _ in 1...2 { await #expect(throws: NativeFailure.transport) { _ = try await rig.trustedClient(device).connect() } }
    rig.power.locked.update { $0 = false }
    rig.stack.setScreenLocked(false)
    let unused = try #require(try await rig.trustedClient(device).connect())

    #expect(try await rig.trustedClient(device).connect(revoke: true) == nil)
    #expect(rig.stack.registeredCount == 0 && rig.store.saved.value.isEmpty && rig.events.value.last == .registeredCountChanged(0))
    await #expect(throws: NativeFailure.trust) { _ = try await rig.trustedClient(device).connect() }
    let (late, lateReader) = try await rig.openMedia(unused) // the invitation went with the device
    guard case .error("auth") = try await lateReader.next(timeout: .seconds(8)) else { Issue.record("revoked invitation"); return }
    late.close()
}

@Test func macHostTrustedWireAnswersBusyOrOneFlatRejection() async throws {
    let rig = try await Rig(), device = try await rig.registeredDevice()
    func request(_ operation: String, id: String, value: String = "", key: String = "") -> [String: Any] {
        ["op": operation, "id": id, "name": "거실 Mac", "value": value, "key": key]
    }
    let stranger = Invitation.encodeBase64URL(Data(repeating: 9, count: 32)), rejected = "127 {\"code\":\"rejected\"}"
    for bad in [request("connect", id: stranger), request("revoke", id: stranger), request("connect", id: device.id, key: stranger),
                request("register", id: stranger, value: stranger, key: stranger), request("list", id: device.id), ["op": "connect"]] {
        #expect(try await rawReply(rig, bad) == rejected)
    }
    #expect(try await rawReply(rig, request("connect", id: device.id)).hasPrefix("1 {\"nonce\":\""))
    // The right id with the wrong secret gets a challenge and then the same answer.
    let forged = SavedNativeDevice(id: device.id, name: device.name, address: device.address, certificateSHA256: rig.pin, secret: Data(repeating: 5, count: 32))
    await #expect(throws: NativeFailure.trust) { _ = try await rig.trustedClient(forged).connect() }
    await #expect(throws: NativeFailure.trust) { _ = try await rig.trustedClient(forged).connect(revoke: true) }
    #expect(rig.stack.registeredCount == 1)
}

@Test func macHostDeviceListIsBoundedAndChangesOnlyWhenStored() throws {
    let store = MemoryDevices(), devices = try MacHostTrustedDevices(store: store)
    func device(_ byte: UInt8, name: String = "Mac") -> MacHostTrustedDevice {
        MacHostTrustedDevice(id: Invitation.encodeBase64URL(Data(repeating: byte, count: 32)), name: name, secret: Data(repeating: byte, count: 32))
    }
    for byte in 1...16 { try devices.add(device(UInt8(byte))) }
    #expect(throws: HostErrorCode.busy) { try devices.add(device(17)) }
    try devices.add(device(3, name: "새 이름"))
    #expect(devices.count == MacHostTrustedDevices.maximumDevices && devices.device(device(3).id)?.name == "새 이름")
    store.fails.update { $0 = true }
    #expect(throws: (any Error).self) { try devices.remove(device(1).id) }
    #expect(devices.count == 16 && devices.device(device(1).id) != nil)
    #expect(throws: (any Error).self) { try devices.add(MacHostTrustedDevice(id: "x", name: "Mac", secret: Data())) }
    store.saved.update { $0 = [device(1), device(1)] }
    #expect(throws: NativeFailure.malformed) { _ = try MacHostTrustedDevices(store: store) }
}

@Test func macHostPortsOpenAgainRightAfterSharingStops() async throws {
    let first = try await Rig()
    _ = try await first.stack.startNumber()
    let used = first.stack.ports
    first.stack.stop()
    await #expect(throws: (any Error).self) { _ = try await first.stack.startNumber() }
    for _ in 1...5 {
        let next = try await Rig { $0.trustedPort = used.trusted; $0.enrollmentPort = used.enrollment; $0.discoveryPort = used.discovery }
        _ = try await next.stack.startNumber(); _ = try await next.stack.startNumber()
        #expect(next.stack.ports.trusted == used.trusted && next.stack.ports.enrollment == used.enrollment)
        next.stack.stop()
    }
}

// MARK: Model

private final class FakeSharing: MacHostSharing {
    let certificateSHA256 = "ab12cd34" + String(repeating: "0", count: 56), registeredCount = 2
    let calls = Box<[String]>([]), startFails = Box(false)
    let sink = Box<(@Sendable (MacHostSharingEvent) -> Void)?>(nil)
    func start() async throws { calls.update { $0.append("start") }; if startFails.value { throw NativeFailure.transport } }
    func startNumber() async throws -> String { calls.update { $0.append("number") }; return "01234567" }
    func respondToApproval(_ id: UUID, allow: Bool) { calls.update { $0.append(allow ? "allow" : "decline") } }
    func setScreenLocked(_ locked: Bool) { calls.update { $0.append(locked ? "lock" : "unlock") } }
    func stop() { calls.update { $0.append("stop") } }
    func send(_ event: MacHostSharingEvent) { sink.value?(event) }
}

@MainActor private struct ModelRig {
    let sharing = FakeSharing(), touched = Box<[String]>([])
    let permissions = Box(MacHostPermissions(screenRecording: true, accessibility: true)), addresses = Box([hostAddress])
    let model: MacHostModel
    init() {
        let sharing = sharing, touched = touched, permissions = permissions, addresses = addresses
        model = MacHostModel(environment: MacHostEnvironment(
            permissions: { touched.update { $0.append("permissions") }; return permissions.value },
            requestPermissions: { _ in touched.update { $0.append("request") } },
            addresses: { touched.update { $0.append("addresses") }; return addresses.value },
            prepare: { sink in
                touched.update { $0.append("prepare") }
                sharing.sink.update { $0 = sink }
                return MacHostEnvironment.Prepared(sharing: sharing, hasNewIdentity: false)
            }))
    }
}

@Test @MainActor func macHostModelIsInertUntilSharingStarts() async throws {
    let rig = ModelRig(), model = rig.model
    model.approve(); model.decline(); model.makeNumber(); model.stopSharing()
    #expect(rig.touched.value.isEmpty && rig.sharing.calls.value.isEmpty && model.phase == .idle && !model.isSharing)

    rig.permissions.update { $0.accessibility = false }
    #expect(model.startSharing() == nil)
    #expect(model.phase == .failed(.permissions(rig.permissions.value)) && rig.touched.value == ["permissions", "request"])
    rig.permissions.update { $0.accessibility = true }; rig.addresses.update { $0 = [] }
    #expect(model.startSharing() == nil && model.phase == .failed(.network) && !rig.touched.value.contains("prepare"))

    rig.addresses.update { $0 = [hostAddress] }; rig.sharing.startFails.update { $0 = true }
    await model.startSharing()?.value
    #expect(model.phase == .failed(.start) && rig.sharing.calls.value == ["start", "stop"])
}

@Test @MainActor func macHostModelFollowsOneViewerFromNumberToEnd() async throws {
    let rig = ModelRig(), model = rig.model
    await model.startSharing()?.value
    #expect(model.phase == .waiting && model.pairingCode == "01234567" && model.fingerprint == "AB12 CD34 0000 0000")
    #expect(model.registeredCount == 2 && model.addresses == [hostAddress] && !model.canMakeNumber && model.startSharing() == nil)

    let request = MacHostServer.ApprovalRequest(id: UUID(), viewerName: "거실 Mac", address: "192.168.50.30")
    rig.sharing.send(.numberEnded(.delivered)); rig.sharing.send(.media(.approvalRequested(request)))
    try await eventually("request") { model.phase == .approval }
    #expect(model.approvalRequest == request && model.pairingCode == nil && model.viewerName == "거실 Mac")
    model.decline(); model.approve() // the second answer has nothing left to answer
    #expect(model.phase == .waiting && rig.sharing.calls.value == ["start", "number", "decline"])
    rig.sharing.send(.media(.viewerEnded(.declined))); rig.sharing.send(.media(.approvalRequested(request)))
    try await eventually("second request") { model.approvalRequest != nil }
    model.approve()
    #expect(model.phase == .preparing && rig.sharing.calls.value.last == "allow")
    rig.sharing.send(.media(.streaming(profile))); rig.sharing.send(.registeredCountChanged(3))
    try await eventually("streaming") { model.phase == .streaming && model.registeredCount == 3 }

    // A lock ends the viewer and nothing else.
    let center = NotificationCenter(), monitor = NativePowerMonitor()
    monitor.bind(host: model, lockCenter: center)
    center.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
    #expect(model.isScreenLocked && model.isSharing && rig.sharing.calls.value.last == "lock")
    rig.sharing.send(.media(.viewerEnded(.capture)))
    try await eventually("viewer ended") { model.phase == .waiting && model.viewerName == nil && model.notice != nil }
    center.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
    #expect(!model.isScreenLocked && rig.sharing.calls.value.last == "unlock")
    // A registered viewer is named once it is really here, not when it is let in.
    rig.sharing.send(.returning(name: "침실 Mac")); rig.sharing.send(.registeredCountChanged(4))
    try await eventually("returning") { model.registeredCount == 4 }
    #expect(model.viewerName == nil && model.canMakeNumber)
    rig.sharing.send(.media(.streaming(profile))); try await eventually("returned") { model.viewerName == "침실 Mac" }
    rig.sharing.send(.media(.viewerEnded(nil))); try await eventually("left again") { model.phase == .waiting && model.viewerName == nil }
    await model.makeNumber()?.value
    #expect(model.pairingCode == "01234567" && !model.canMakeNumber)

    model.stopSharing()
    #expect(model.phase == .idle && model.pairingCode == nil && model.fingerprint == nil && rig.sharing.calls.value.last == "stop")
    rig.sharing.send(.media(.approvalRequested(request))) // from a run that is over
    try await Task.sleep(for: .milliseconds(50))
    #expect(model.phase == .idle && model.approvalRequest == nil)
}

@Test @MainActor func macHostModelStopWinsOverAStartInFlight() async throws {
    let rig = ModelRig(), start = rig.model.startSharing()
    rig.model.stopSharing()
    await start?.value
    #expect(rig.model.phase == .idle && rig.model.pairingCode == nil && rig.sharing.calls.value == ["stop"])
    await rig.model.startSharing()?.value
    rig.sharing.send(.media(.listenerFailed))
    try await eventually("failure") { rig.model.phase == .failed(.stopped) }
    #expect(rig.sharing.calls.value.last == "stop")
}
