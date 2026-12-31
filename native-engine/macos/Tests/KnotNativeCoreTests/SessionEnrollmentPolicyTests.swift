// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
import KnotNativeCore
@testable import KnotNativePreview

@Suite struct SessionEnrollmentPolicyTests {
    private static func makeInvitation(host: String = "192.168.1.20", pinHex: String = String(repeating: "a", count: 64)) throws -> Invitation {
        let token = Invitation.encodeBase64URL(Data(repeating: 0x22, count: 32))
        let json = try JSONSerialization.data(
            withJSONObject: ["v": 1, "address": host, "port": 48631, "certificateSHA256": pinHex, "token": token],
            options: [.sortedKeys]
        )
        return try Invitation("knot-native:v1:" + Invitation.encodeBase64URL(json))
    }

    @Test func adoptionHandlesStoreUnavailableTemporaryAndExistingEndpoints() throws {
        let inv = try Self.makeInvitation(host: "192.168.1.20")
        let unavailable = NativeEnrollmentAdoption.resolve(
            invitation: inv, savedDevices: [], storeUnavailable: true, rememberThisPC: true)
        #expect(unavailable.credential == .storeUnavailable)
        #expect(unavailable.event == .numberStoreUnavailable)
        #expect(!unavailable.shouldPendingRegister)

        let temporary = NativeEnrollmentAdoption.resolve(
            invitation: inv, savedDevices: [], storeUnavailable: false, rememberThisPC: true)
        #expect(temporary.credential == .none)
        #expect(temporary.event == .numberTemporary)
        #expect(temporary.shouldPendingRegister)
        #expect(!temporary.adoptedExisting)

        let saved = try NativeTrustedClient.newDevice(invitation: inv, name: "Office PC")
        let adoptedSame = NativeEnrollmentAdoption.resolve(
            invitation: inv, savedDevices: [saved], storeUnavailable: false, rememberThisPC: true)
        #expect(adoptedSame.adoptedExisting)
        #expect(adoptedSame.credential == .saved)
        #expect(adoptedSame.event == .numberAdoptedSaved)
        #expect(!adoptedSame.shouldPendingRegister)

        let movedInv = try Self.makeInvitation(host: "100.64.0.9")
        let adoptedMoved = NativeEnrollmentAdoption.resolve(
            invitation: movedInv, savedDevices: [saved], storeUnavailable: false, rememberThisPC: true)
        #expect(adoptedMoved.adoptedExisting)
        #expect(adoptedMoved.credential == .authenticatedEndpoint)
        #expect(adoptedMoved.event == .numberAdoptedEndpoint)
        #expect(adoptedMoved.authenticatedEndpoint?.address == "100.64.0.9")

        let duplicate = try NativeTrustedClient.newDevice(invitation: inv, name: "Office PC Copy")
        let ambiguous = NativeEnrollmentAdoption.resolve(
            invitation: inv, savedDevices: [saved, duplicate], storeUnavailable: false, rememberThisPC: true)
        #expect(!ambiguous.adoptedExisting)
        #expect(ambiguous.credential == .ambiguous)
        #expect(ambiguous.event == .numberAmbiguous)
        #expect(!ambiguous.shouldPendingRegister)
    }

    @Test func updateResumeWindowAndCandidateRules() throws {
        let inv = try Self.makeInvitation()
        let saved = try NativeTrustedClient.newDevice(invitation: inv, name: "Desk PC")

        #expect(NativeUpdateResumeStore.isValidWindow(expiry: 1_100, now: 1_000))
        #expect(!NativeUpdateResumeStore.isValidWindow(expiry: 1_000, now: 1_000))
        #expect(!NativeUpdateResumeStore.isValidWindow(expiry: 1_301, now: 1_000))

        #expect(NativeUpdateResumeStore.candidate(
            recovery: .current(saved), active: true, hasPendingReconnect: false, authorizedDevice: saved) == saved)
        #expect(NativeUpdateResumeStore.candidate(
            recovery: .current(saved), active: false, hasPendingReconnect: false, authorizedDevice: saved) == nil)
        #expect(NativeUpdateResumeStore.candidate(
            recovery: .suspended(saved), active: false, hasPendingReconnect: true, authorizedDevice: saved) == saved)
        #expect(NativeUpdateResumeStore.candidate(
            recovery: nil, active: true, hasPendingReconnect: true, authorizedDevice: saved) == nil)
    }

    @Test func statusFormatterMatchesExpectedCopy() {
        #expect(NativeSessionStatusFormatter.streaming(
            displayBehind: false, inputRecovery: false, hasSelectedTrustedDevice: true)
            == "Receiving the host desktop. Registered device; encrypted connection.")
        #expect(NativeSessionStatusFormatter.streaming(
            displayBehind: true, inputRecovery: true, hasSelectedTrustedDevice: false)
            == "Display is behind; still receiving decoded images. Input paused; click the desktop to resume.")
        #expect(NativeSessionStatusFormatter.reconnectScheduled(delaySeconds: 15)
            == "연결이 끊겼어요. 15초 후 등록된 PC에 다시 연결해요. 복구될 때까지 계속 시도해요.")
        #expect(NativeSessionStatusFormatter.sleepClose(hasCandidate: true).contains("복귀하면"))
        #expect(NativeSessionStatusFormatter.sleepClose(hasCandidate: false).contains("새 번호로"))
    }

    @Test func inputGateEnforcesStreamingControlAndVideoBlockRules() {
        let open = NativeSessionInputGate(
            isStreaming: true, inputRecovery: false, fileUIInputSuspended: false, videoBlocksInput: false)
        #expect(open.canSendInput)
        #expect(open.canPrepareClipboard)
        #expect(!open.canResumeVideo)
        #expect(open.canSendControl(kind: .clipboardRequest))
        #expect(open.canSendControl(kind: .qualityFeedback))
        #expect(!open.canSendControl(kind: .videoControl))
        #expect(open.canCaptureExplorerDrag(nonceCount: 16, hasFiles: true, filesBusy: false))
        #expect(!open.canCaptureExplorerDrag(nonceCount: 15, hasFiles: true, filesBusy: false))
        #expect(!open.canCaptureExplorerDrag(nonceCount: 16, hasFiles: true, filesBusy: true))

        let videoBlocked = NativeSessionInputGate(
            isStreaming: true, inputRecovery: false, fileUIInputSuspended: false, videoBlocksInput: true)
        #expect(videoBlocked.canResumeVideo)
        #expect(!videoBlocked.canSendInput)
        #expect(!videoBlocked.canPrepareClipboard)
        #expect(!videoBlocked.canSendControl(kind: .clipboardRequest))
        #expect(videoBlocked.canSendControl(kind: .qualityFeedback))

        let suspended = NativeSessionInputGate(
            isStreaming: true, inputRecovery: false, fileUIInputSuspended: true, videoBlocksInput: true)
        #expect(!suspended.canResumeVideo)
        #expect(!suspended.canSendControl(kind: .qualityFeedback))
    }
}
