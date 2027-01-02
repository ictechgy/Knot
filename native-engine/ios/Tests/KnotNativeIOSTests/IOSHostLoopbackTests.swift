// SPDX-License-Identifier: GPL-3.0-only
import CoreGraphics
import Foundation
import KnotNativeCore
import Security
import Testing
@testable import KnotNativeIOS
@testable import KnotNativePreview

private func isPress(_ action: HostInputEffect.Action) -> Bool { if case .button(.left, down: true, _, _) = action { true } else { false } }
private func isLift(_ action: HostInputEffect.Action) -> Bool { if case .button(.left, down: false, _, _) = action { true } else { false } }
private let pressA = HostInputEffect.Action.key(code: 0, down: true, isRepeat: false)
private let liftA = HostInputEffect.Action.key(code: 0, down: false, isRepeat: false)

/// Serialized: each test runs a whole host, an encoder and a decoder.
@Suite(.serialized) @MainActor struct IOSHostLoopbackTests {

    // MARK: The way in

    @Test func aNewModelTouchesNothing() async throws {
        #expect(EnrollmentWire.enrollmentPort == 48632 && EnrollmentWire.discoveryPort == 48633 && IOSTrustedClient.port == 48635)
        let product = IOSEnrollmentClient.Network()
        #expect(product.enrollmentPort == 48632 && product.discoveryPort == 48633 && !product.allowLoopback && product.advertisedAddress == nil)
        let rig = try await LoopbackRig(), model = IOSViewerModel(viewerName: viewerName, environment: rig.environment)
        model.connectNumber(); model.connectReviewed(); model.connectSaved("x"); model.releaseInput(); model.disconnect()
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.opened.value.isEmpty && rig.keychain.calls.value == 0 && rig.path.value == nil)
        #expect(model.phase == .idle && !model.pairing.isSearching && model.pairing.hosts.isEmpty && model.savedHosts.isEmpty)
    }

    @Test func aNumberLeadsToPictureInputAndRegistration() async throws {
        let rig = try await LoopbackRig(), model = IOSViewerModel(viewerName: viewerName, environment: rig.environment)
        model.handleScenePhase(.active)
        try await rig.pair(model)
        #expect(model.hostOS == .macos && model.videoSize == CGSize(width: 320, height: 240))
        #expect(rig.events.value.contains(.numberEnded(.delivered)))
        #expect(model.renderer.layer.sampleBufferRenderer.status != .failed)

        // One finger on the trackpad: a tap is a click where the pointer already is.
        let view = try #require(MobileViewportRect(viewWidth: 800, viewHeight: 600, contentWidth: 320, contentHeight: 240)), now = ContinuousClock.now
        var trackpad = MobileTrackpadTranslator(hostOS: model.hostOS)
        var packets = trackpad.touch(MobileTouchFrame(fingers: 1, x: 400, y: 300, at: now), in: view)
        packets += trackpad.touch(MobileTouchFrame(fingers: 0, x: 400, y: 300, at: now + .milliseconds(60)), in: view)
        packets += trackpad.tick(now: now + .seconds(1))
        #expect(!packets.isEmpty && packets.allSatisfy { model.send($0) })
        try await eventually("trackpad click") { rig.actions.contains(where: isPress) && rig.actions.contains(where: isLift) }
        // A finger on the picture itself: the click lands under it.
        rig.forgetActions()
        var direct = MobileDirectTouchTranslator(hostOS: model.hostOS)
        packets = direct.touch(MobileTouchFrame(fingers: 1, x: 200, y: 150, at: now), in: view)
        packets += direct.touch(MobileTouchFrame(fingers: 0, x: 200, y: 150, at: now + .milliseconds(60)), in: view)
        packets += direct.tick(now: now + .seconds(1))
        #expect(!packets.isEmpty && packets.allSatisfy { model.send($0) })
        try await eventually("touch click") { rig.actions.contains(where: isLift) }
        guard case .button(_, _, let point, _) = try #require(rig.actions.first(where: isPress)) else { return }
        #expect(abs(point.x - 250) < 2 && abs(point.y - 250) < 2)
        // A hardware key by its HID usage, then text from the soft keyboard.
        rig.forgetActions()
        var keys = HIDKeyOwnership()
        let typed = [keys.press(0x04), keys.release(0x04), try Input.text("한글")].compactMap { $0 }
        #expect(typed.count == 3 && typed.allSatisfy { model.send($0) })
        try await eventually("keyboard") { rig.actions == [pressA, liftA, .text("한글")] }

        try await eventually("registered: \(model.notice ?? "-")") { !model.savedHosts.isEmpty }
        let host = try #require(model.savedHosts.first)
        #expect(model.notice == IOSViewerMessages.registered && host.name == "서재 Mac" && host.addresses == [hostAddress] && host.certificateSHA256 == rig.pin)
        #expect(rig.registered.map(\.id) == [host.id] && rig.registered.first?.name == viewerName)
        #expect(try IOSTrustedStore(access: rig.keychain).load() == [host])
        #expect(rig.opened.value == ["discovery", "enrollment", "media", "trusted " + hostAddress])
        model.disconnect()
        #expect(model.phase == .idle && rig.path.value == nil)
        try await eventually("viewer left") { rig.viewersEnded == 1 }
    }

    @Test func aTypedAddressWorksWithoutSavingAnything() async throws {
        let rig = try await LoopbackRig(), model = IOSViewerModel(viewerName: viewerName, environment: rig.environment)
        model.pairing.code = try await rig.stack.startNumber(); model.pairing.remembers = false
        for refused in ["", "8.8.8.8", "127.0.0.1", "mac.local"] { model.pairing.address = refused; #expect(model.pairing.request == nil) }
        model.pairing.address = " \(hostAddress) "
        model.connectNumber()
        try await eventually("approval: \(model.status)") { rig.approvals.count == 1 && model.phase == .approval }
        rig.stack.respondToApproval(try #require(rig.approvals.first).id, allow: true)
        try await eventually("streaming: \(model.status)") { model.phase == .streaming }
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.registered.isEmpty && rig.keychain.calls.value == 0 && model.savedHosts.isEmpty && model.notice == nil)
        // Nothing may renew a visit that was not saved.
        model.handleScenePhase(.inactive); model.handleScenePhase(.background)
        #expect(model.phase == .failed)
        model.handleScenePhase(.active)
        #expect(model.phase == .failed && rig.opened.value == ["enrollment", "media"])
    }

    // MARK: Coming back

    @Test func theBackgroundEndsTheSessionAndTheForegroundResumesItWithoutANumber() async throws {
        let rig = try await LoopbackRig(), (model, host) = try await rig.pairedAndSaved()
        rig.forgetActions()
        var keys = HIDKeyOwnership()
        let held = try #require([keys.press(0x04)].first ?? nil)
        #expect(model.send(held)) // and never let go before the app leaves
        try await eventually("key down") { rig.actions == [pressA] }
        model.handleScenePhase(.inactive)
        #expect(model.inputPaused && !model.acceptsInput)
        model.handleScenePhase(.background)
        #expect(model.phase == .reconnecting && rig.path.value == nil)
        try await eventually("viewer left") { rig.viewersEnded == 1 }
        #expect(rig.actions == [pressA, liftA]) // released, and only once
        let before = rig.opened.value
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.phase == .reconnecting && rig.opened.value == before) // nothing runs in the background

        model.handleScenePhase(.inactive); model.handleScenePhase(.active)
        try await eventually("streaming again: \(model.status)") { model.phase == .streaming }
        #expect(Array(rig.opened.value.dropFirst(before.count)) == ["trusted " + hostAddress, "media"])
        #expect(rig.approvals.count == 1 && rig.events.value.contains(.returning(name: viewerName)) && model.savedHosts == [host])
        rig.forgetActions()
        #expect(try model.acceptsInput && model.send(Input.pointer(action: 1, x: 32768, y: 32768)))
        try await eventually("input works again") { rig.actions.contains(where: isPress) }
        model.disconnect()
    }

    @Test func aLockedMacSaysBusyUntilItIsUnlockedAndARevokedDeviceStaysOut() async throws {
        let rig = try await LoopbackRig(), (model, host) = try await rig.pairedAndSaved(), device = try #require(rig.registered.first)
        rig.lock(true)
        try await eventually("sent away") { model.phase != .streaming }
        // The port stays open and says so, which is what keeps the viewer trying.
        for _ in 1...2 { #expect(try await rig.trustedAnswer(device) == #"{"code":"busy"}"#) }
        let tries = rig.opened.value.count { $0.hasPrefix("trusted") }
        try await eventually("keeps trying") { rig.opened.value.count { $0.hasPrefix("trusted") } >= tries + 2 }
        #expect([.reconnecting, .connecting].contains(model.phase) && rig.stack.registeredCount == 1)
        rig.lock(false)
        try await eventually("streaming again: \(model.status)") { model.phase == .streaming }
        #expect(rig.approvals.count == 1)

        model.forget(host.id)
        #expect(model.phase == .idle && model.savedHosts.isEmpty)
        try await eventually("revoked") { rig.stack.registeredCount == 0 && rig.registered.isEmpty }
        #expect(try IOSTrustedStore(access: rig.keychain).load().isEmpty)
        await #expect(throws: NativeFailure.trust) { _ = try await rig.trustedClient(host).connect() }
        // A device that still has the old credential is told once, and does not insist.
        try IOSTrustedStore(access: rig.keychain).upsert(host)
        model.loadSavedHosts(); model.connectSaved(host.id)
        try await eventually("refused") { model.phase == .failed }
        let after = rig.opened.value
        try await Task.sleep(for: .milliseconds(400))
        #expect(model.phase == .failed && rig.opened.value == after && after.last == "trusted " + hostAddress)
    }

    @Test func anotherNumberFromASavedMacRenewsItInsteadOfAddingASecond() async throws {
        let rig = try await LoopbackRig(), (model, host) = try await rig.pairedAndSaved()
        try await rig.trustedClient(host).revoke() // the Mac forgot this device, which cannot know
        model.disconnect()
        try await eventually("viewer left") { rig.viewersEnded == 1 }
        #expect(rig.registered.isEmpty)
        try await rig.pair(model)
        try await eventually("registered again: \(model.notice ?? "-")") { model.notice != nil }
        #expect(model.notice == IOSViewerMessages.registered && rig.registered.map(\.id) == [host.id] && model.savedHosts == [host])
        model.disconnect()
    }

    // MARK: Failing closed

    @Test func aWrongCertificateStopsWithoutTryingAnotherAddress() async throws {
        let rig = try await LoopbackRig()
        let stranger = try IOSSavedHost(id: Invitation.encodeBase64URL(Data(repeating: 1, count: 32)), name: "서재 Mac",
                                        addresses: [hostAddress, "100.64.0.9"], certificateSHA256: String(repeating: "0", count: 64), secret: Data(repeating: 2, count: 32))
        await #expect(throws: NativeFailure.certificatePinMismatch) { _ = try await rig.trustedClient(stranger).connect() }
        #expect(rig.opened.value == ["trusted " + hostAddress])
        rig.opened.update { $0 = [] }
        try IOSTrustedStore(access: rig.keychain).save([stranger])
        let model = IOSViewerModel(viewerName: viewerName, environment: rig.environment)
        model.loadSavedHosts(); model.connectSaved(stranger.id)
        try await eventually("failed") { model.phase == .failed }
        #expect(model.status.contains("인증서가 연결 정보와 달라"))
        try await Task.sleep(for: .milliseconds(400))
        #expect(model.phase == .failed && rig.opened.value == ["trusted " + hostAddress] && rig.events.value.isEmpty)
    }

    @Test func aWrongNumberGetsNoInvitation() async throws {
        let rig = try await LoopbackRig(), model = IOSViewerModel(viewerName: viewerName, environment: rig.environment)
        let code = try await rig.stack.startNumber(), wrong = code == "00000000" ? "00000001" : "00000000"
        await model.pairing.find()?.value
        let found = try #require(model.pairing.hosts.first)
        model.pairing.select(found.id); model.pairing.code = wrong
        model.connectNumber()
        try await eventually("refused") { model.phase == .failed }
        #expect(model.status.contains("번호가 맞지 않아요") && model.fingerprint == nil)
        // No grant, so nothing to open, nobody to allow and nothing to remember.
        #expect(rig.opened.value == ["discovery", "enrollment"] && rig.events.value.isEmpty && rig.keychain.calls.value == 0)
        await #expect(throws: EnrollmentFailure.authentication) {
            _ = try await rig.enrollment.enroll(IOSPairingRequest(host: .found(found), code: wrong, remembers: false), viewerName: viewerName)
        }
        await #expect(throws: EnrollmentFailure.invalidCode) {
            _ = try await rig.enrollment.enroll(IOSPairingRequest(host: .found(found), code: "1234567", remembers: false), viewerName: viewerName)
        }
        // The number itself survives a wrong guess, and is then good exactly once.
        let right = IOSPairingRequest(host: .found(found), code: code, remembers: false)
        #expect(try await rig.enrollment.enroll(right, viewerName: viewerName).invitation.certificateSHA256 == rig.pin)
        await #expect(throws: EnrollmentFailure.self) { _ = try await rig.enrollment.enroll(right, viewerName: viewerName) }
    }

    @Test func anUnreadableKeychainItemIsNeverOverwritten() async throws {
        let rig = try await LoopbackRig(), model = IOSViewerModel(viewerName: viewerName, environment: rig.environment), store = IOSTrustedStore(access: rig.keychain)
        let host = try IOSSavedHost(id: Invitation.encodeBase64URL(Data(repeating: 1, count: 32)), name: "거실 Mac",
                                    addresses: ["10.0.0.4"], certificateSHA256: String(repeating: "a", count: 64), secret: Data(repeating: 2, count: 32))
        try store.save([host])
        let kept = try #require(rig.keychain.item.value)
        rig.keychain.readFailure.update { $0 = errSecInteractionNotAllowed }
        try await rig.pair(model)
        try await eventually("told") { model.notice != nil }
        // The Mac was not even asked, and the picture goes on.
        #expect(model.notice?.contains("목록을 읽지 못해") == true && model.phase == .streaming)
        #expect(rig.keychain.item.value == kept && rig.registered.isEmpty && rig.opened.value == ["discovery", "enrollment", "media"])
        #expect(throws: IOSKeychainFailure(operation: .read, status: errSecInteractionNotAllowed)) { try store.save([]) }
        rig.keychain.readFailure.update { $0 = nil }
        #expect(try store.load() == [host])
        rig.keychain.item.update { $0 = Data("?".utf8) }
        #expect(throws: (any Error).self) { try store.upsert(host) }
        #expect(rig.keychain.item.value == Data("?".utf8))
        model.disconnect()
    }

    @Test func aDeviceThatCannotBeSavedIsRemovedFromTheMacAgain() async throws {
        let rig = try await LoopbackRig(), model = IOSViewerModel(viewerName: viewerName, environment: rig.environment)
        rig.keychain.writeFailure.update { $0 = errSecNotAvailable }
        try await rig.pair(model)
        try await eventually("told") { model.notice != nil }
        #expect(model.notice?.contains("저장하지 못해") == true)
        // Registered, then revoked: both counts reached the Mac.
        try await eventually("revoked") { rig.events.value.suffix(2) == [.registeredCountChanged(1), .registeredCountChanged(0)] }
        #expect(rig.registered.isEmpty && rig.keychain.item.value == nil && model.savedHosts.isEmpty && model.phase == .streaming)
        // Without a saved host there is nothing to come back to.
        model.handleScenePhase(.background)
        #expect(model.phase == .failed)
    }

    @Test func registrationUndoesOnlyWhatItMayHaveDone() async throws {
        let text = try JSONSerialization.data(withJSONObject: ["v": 1, "address": hostAddress, "port": 48631, "certificateSHA256": String(repeating: "b", count: 64),
                                                               "token": Invitation.encodeBase64URL(Data(repeating: 5, count: 32))])
        let enrolled = IOSEnrolledHost(name: "서재 Mac", invitation: try Invitation("knot-native:v1:" + Invitation.encodeBase64URL(text)))
        func others(_ count: Int) throws -> [IOSSavedHost] {
            try (0..<count).map { try IOSSavedHost(id: Invitation.encodeBase64URL(Data(repeating: UInt8($0 + 1), count: 32)), name: "Mac", addresses: ["10.0.0.4"],
                                                   certificateSHA256: String(repeating: "a", count: 62) + String(format: "%02x", $0), secret: Data(repeating: 2, count: 32)) }
        }
        // A lost answer may hide a registration. A refusal or a full list cannot.
        for (saved, answer, failure, calls) in [(0, NativeFailure.transport, IOSHostRegistrar.Failure.refused, ["register", "revoke"]),
                                                (0, .trust, .refused, ["register"]), (16, .transport, .full, [])] {
            let store = IOSTrustedStore(access: MemoryKeychain()), heard = Box<[String]>([])
            try store.save(others(saved))
            let registrar = IOSHostRegistrar(store: store, register: { _, _, _ in heard.update { $0.append("register") }; throw answer },
                                             revoke: { _, _ in heard.update { $0.append("revoke") } })
            await #expect(throws: failure) { _ = try await registrar.save(enrolled, viewerName: viewerName) }
            try await eventually("calls") { heard.value.count >= calls.count }
            try await Task.sleep(for: .milliseconds(50))
            #expect(try heard.value == calls && store.load().count == saved)
        }
    }

    @Test func leavingWhileTheNumberIsCheckedEndsItAtOnce() async throws {
        let rig = try await LoopbackRig(), model = IOSViewerModel(viewerName: viewerName, environment: rig.environment)
        // Nobody answers here: the number was never shown, so the search runs its full time.
        model.pairing.address = hostAddress; model.pairing.code = "12345678"
        model.connectNumber()
        try await eventually("asked") { rig.opened.value == ["enrollment"] }
        model.disconnect()
        #expect(model.phase == .idle && !model.isBusy)
        let search = Task { try await rig.enrollment.discover() }, began = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(50))
        search.cancel()
        await #expect(throws: EnrollmentFailure.cancelled) { _ = try await search.value }
        #expect(ContinuousClock.now - began < .seconds(1) && rig.events.value.isEmpty && rig.opened.value == ["enrollment"])
    }
}
