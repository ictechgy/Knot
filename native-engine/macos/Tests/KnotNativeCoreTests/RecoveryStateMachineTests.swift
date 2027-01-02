import Foundation
import Testing
import KnotNativeApple
import KnotNativeCore
@testable import KnotNativePreview

struct RecoveryStateMachineTests {
    private func sampleDevice(address: String = "192.168.1.10", pinByte: UInt8 = 0xaa) throws -> SavedNativeDevice {
        let pin = String(repeating: String(format: "%02x", pinByte), count: 32)
        let token = Invitation.encodeBase64URL(Data(repeating: 9, count: 32))
        let json = try JSONSerialization.data(
            withJSONObject: ["v": 1, "address": address, "port": 48631, "certificateSHA256": pin, "token": token],
            options: [.sortedKeys]
        )
        let invitation = try Invitation("knot-native:v1:" + Invitation.encodeBase64URL(json))
        return try NativeTrustedClient.newDevice(invitation: invitation, name: "Office PC")
    }

    @Test func backoffSaturatesAtThirtySecondsWithoutOverflow() {
        var attempt = 0
        var sequence: [Int64] = []
        for _ in 0..<9 {
            let step = NativeRecoveryPolicy.nextBackoff(attempt: attempt)
            sequence.append(step.delaySeconds)
            attempt = step.nextAttempt
        }
        #expect(sequence == [1, 2, 4, 8, 16, 30, 30, 30, 30])
        #expect(attempt == NativeRecoveryPolicy.delays.count)
    }

    @Test func hostErrorCodesPreserveFixedDiagnosticCategories() {
        #expect(NativeRecoveryPolicy.issue(forHostErrorCode: "timeout") == .hostTimeout)
        #expect(NativeRecoveryPolicy.issue(forHostErrorCode: "busy") == .hostBusy)
        #expect(NativeRecoveryPolicy.issue(forHostErrorCode: "capture") == .hostCapture)
        #expect(NativeRecoveryPolicy.issue(forHostErrorCode: "display") == .hostDisplay)
        #expect(NativeRecoveryPolicy.issue(forHostErrorCode: "encoder") == .hostEncoder)
        #expect(NativeRecoveryPolicy.issue(forHostErrorCode: "auth") == .hostAuth)
        #expect(NativeRecoveryPolicy.issue(forHostErrorCode: "input") == .hostInput)
        #expect(NativeRecoveryPolicy.issue(forHostErrorCode: "protocol") == .hostProtocol)
        #expect(NativeRecoveryPolicy.issue(forHostErrorCode: "unknown-code") == .hostFailure)
    }

    @Test func remoteRegistrationFailureDoesNotDirectUserToKeychain() {
        let remoteMsg = NativeRecoveryPolicy.registrationFailureMessage(
            stage: .remoteRegister, error: NativeFailure.transport)
        #expect(!remoteMsg.contains("키체인"))
        #expect(remoteMsg.contains("Windows"))

        let localRevokedMsg = NativeRecoveryPolicy.registrationFailureMessage(
            stage: .localWrite,
            error: NativeDeviceKeychainFailure(operation: .add, status: -34018),
            compensationRevoked: true
        )
        #expect(localRevokedMsg.contains("-34018"))
        #expect(localRevokedMsg.contains("자동으로 해제했어요"))
    }

    @Test @MainActor func wakeWithoutSavedCredentialExposesDiagnosticReport() {
        let diagnostics = NativeConnectionDiagnostics(buildIdentity: NativeBuildIdentity(version: "0.1.0-native.19"))
        let snap = NativeRecoverySnapshot(
            autoReconnect: true, credential: .none, isSystemSleeping: false,
            intent: .none, scheduled: false, attempt: 0)
        diagnostics.recordRecovery(.didWake, snapshot: snap)
        #expect(diagnostics.hasVisibleHistory)
        #expect(diagnostics.report.contains("recovery.did-wake"))
        #expect(diagnostics.firstIssue == nil)
    }

    @Test func authorizedDeviceRequiresMatchingSavedCredential() throws {
        let saved = try sampleDevice()
        let other = try sampleDevice(address: "192.168.1.99", pinByte: 0xbb)
        #expect(NativeRecoveryPolicy.authorizedDevice(
            autoReconnect: true, recovery: .current(saved), selected: saved,
            authenticatedEndpoint: nil, savedDevices: [saved]) == saved)
        #expect(NativeRecoveryPolicy.authorizedDevice(
            autoReconnect: false, recovery: .current(saved), selected: saved,
            authenticatedEndpoint: nil, savedDevices: [saved]) == nil)
        #expect(NativeRecoveryPolicy.authorizedDevice(
            autoReconnect: true, recovery: .current(saved), selected: other,
            authenticatedEndpoint: nil, savedDevices: [saved]) == nil)
        #expect(NativeRecoveryPolicy.authorizedDevice(
            autoReconnect: true, recovery: .current(saved), selected: saved,
            authenticatedEndpoint: other, savedDevices: [saved]) == nil)
    }
}
