// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
import KnotNativeApple
import KnotNativeCore
@testable import KnotNativePreview

/// Deterministic seeded chaos & fault-injection suites for pure recovery,
/// deadline, enrollment-adoption, and registration-failure state machines.
/// Zero real network, timers, Keychain, or UI side effects.
struct RecoveryChaosTests {
    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e3779b97f4a7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return z ^ (z >> 31)
        }
        mutating func nextInt(_ upperBound: Int) -> Int {
            Int(next() % UInt64(upperBound))
        }
        mutating func nextBool() -> Bool { (next() & 1) == 1 }
    }

    private func makeInvitation(address: String, pinByte: UInt8) throws -> Invitation {
        let pin = String(repeating: String(format: "%02x", pinByte), count: 32)
        let token = Invitation.encodeBase64URL(Data(repeating: pinByte ^ 0x5a, count: 32))
        let json = try JSONSerialization.data(
            withJSONObject: ["v": 1, "address": address, "port": 48631, "certificateSHA256": pin, "token": token],
            options: [.sortedKeys]
        )
        return try Invitation("knot-native:v1:" + Invitation.encodeBase64URL(json))
    }

    private func makeDevice(address: String, pinByte: UInt8, name: String) throws -> SavedNativeDevice {
        try NativeTrustedClient.newDevice(invitation: makeInvitation(address: address, pinByte: pinByte), name: name)
    }

    @Test func seededRecoveryPolicyInvariantsHoldAcrossChaosSequences() throws {
        let devA = try makeDevice(address: "192.168.10.20", pinByte: 0xaa, name: "Studio PC")
        let devA2 = try devA.atAuthenticatedEndpoint(makeInvitation(address: "100.64.1.20", pinByte: 0xaa))
        let devB = try makeDevice(address: "192.168.10.30", pinByte: 0xbb, name: "Lab PC")
        let pool: [SavedNativeDevice] = [devA, devB]
        let nonRetryCodes = ["auth", "expired", "declined", "encoder", "input", "protocol"]
        let allWireCodes = ["timeout", "busy", "auth", "expired", "declined", "capture", "encoder", "input", "protocol"]

        for seed: UInt64 in [0x1901, 0x2026, 0x4b4e4f54, 0xdeadbeef, 0xcafe1234] {
            var rng = SplitMix64(state: seed)
            var autoReconnect = true
            var saved = pool
            var selected: SavedNativeDevice? = devA
            var recovery: NativeRegisteredRecovery? = .current(devA)
            var authEndpoint: SavedNativeDevice? = nil
            var attempt = 0
            var active = true
            var wakeScheduled = false

            for _ in 0..<60 {
                switch rng.nextInt(9) {
                case 0:
                    autoReconnect = rng.nextBool()
                case 1:
                    saved = rng.nextBool() ? pool : (rng.nextBool() ? [devA] : [])
                case 2:
                    selected = [nil, devA, devB][rng.nextInt(3)]
                case 3:
                    let d = rng.nextBool() ? devA : devB
                    recovery = [nil, .current(d), .transient(d), .suspended(d)][rng.nextInt(4)]
                case 4:
                    authEndpoint = [nil, devA, devA2, devB][rng.nextInt(4)]
                case 5:
                    active = rng.nextBool()
                    wakeScheduled = rng.nextBool()
                case 6:
                    let step = NativeRecoveryPolicy.nextBackoff(attempt: attempt)
                    #expect(step.delaySeconds >= 1 && step.delaySeconds <= 30)
                    #expect(step.nextAttempt >= attempt || attempt >= NativeRecoveryPolicy.delays.count)
                    attempt = step.nextAttempt
                case 7:
                    let code = nonRetryCodes[rng.nextInt(nonRetryCodes.count)]
                    #expect(!NativeRecoveryPolicy.shouldRetryHostError(
                        phaseIsApproval: rng.nextBool(),
                        hasRecoveryDevice: rng.nextBool(),
                        code: code
                    ))
                    #expect(NativeRecoveryPolicy.shouldRetryHostError(
                        phaseIsApproval: rng.nextBool(),
                        hasRecoveryDevice: true,
                        code: rng.nextBool() ? "capture" : "display"
                    ))
                default:
                    let code = allWireCodes[rng.nextInt(allWireCodes.count)]
                    #expect(NativeRecoveryPolicy.issue(forHostErrorCode: code) != .hostFailure)
                }

                let authorized = NativeRecoveryPolicy.authorizedDevice(
                    autoReconnect: autoReconnect,
                    recovery: recovery,
                    selected: selected,
                    authenticatedEndpoint: authEndpoint,
                    savedDevices: saved
                )
                if let target = authorized {
                    #expect(autoReconnect)
                    #expect(recovery != nil)
                    #expect(selected == recovery?.device)
                    #expect(saved.contains(recovery!.device))
                    #expect(target.hasSameCredential(as: recovery!.device))
                } else if autoReconnect, let rec = recovery, selected == rec.device, saved.contains(rec.device) {
                    // Only rejected when authenticatedEndpoint has a mismatched credential.
                    #expect(authEndpoint != nil && !authEndpoint!.hasSameCredential(as: rec.device))
                }

                let sleepCand = NativeRecoveryPolicy.sleepCandidate(
                    recovery: recovery,
                    active: active,
                    wakeScheduled: wakeScheduled,
                    authorizedDevice: authorized
                )
                if recovery == nil || authorized == nil {
                    #expect(sleepCand == nil)
                } else if case .current = recovery, !active {
                    #expect(sleepCand == nil)
                } else if case .suspended = recovery, !wakeScheduled {
                    #expect(sleepCand == nil)
                } else {
                    #expect(sleepCand == authorized)
                }
            }
        }
    }

    @Test func backoffHandlesExtremeAndNegativeAttemptChaosWithoutOverflow() {
        let neg = NativeRecoveryPolicy.nextBackoff(attempt: -999)
        #expect(neg.delaySeconds == 1 && neg.nextAttempt == 1)
        let huge = NativeRecoveryPolicy.nextBackoff(attempt: Int.max - 1)
        #expect(huge.delaySeconds == 30 && huge.nextAttempt == NativeRecoveryPolicy.delays.count)
    }

    @Test func seededDeadlineChaosPreservesVideoControlAndApprovalBudgets() {
        let origin = ContinuousClock.now
        var rng = SplitMix64(state: 0x51a7e)

        for _ in 0..<120 {
            let phaseApproval = rng.nextBool()
            let phaseDecoding = !phaseApproval && rng.nextBool()
            let vcPending = !phaseApproval && rng.nextBool()
            let silenceElapsed = Int64(rng.nextInt(75))
            let approvalElapsed = Int64(rng.nextInt(140))
            let firstImgElapsed = Int64(rng.nextInt(25))
            let vcElapsed = Int64(rng.nextInt(40))
            let now = origin + .seconds(200)

            let input = NativeSessionDeadlineInput(
                phaseIsApproval: phaseApproval,
                phaseIsDecoding: phaseDecoding,
                connectedAt: now - .seconds(approvalElapsed),
                readyAt: now - .seconds(firstImgElapsed),
                lastIncoming: now - .seconds(silenceElapsed),
                videoControlPending: vcPending,
                videoControlPendingBegan: vcPending ? (now - .seconds(vcElapsed)) : nil,
                videoControlResetBegan: nil,
                now: now
            )
            let verdict = NativeSessionDeadlinePolicy.evaluate(input)

            if phaseApproval && approvalElapsed >= NativeSessionDeadlinePolicy.approvalTimeoutSeconds {
                #expect(verdict == .approvalTimeout)
            } else if phaseDecoding && firstImgElapsed >= NativeSessionDeadlinePolicy.firstImageTimeoutSeconds {
                #expect(verdict == .firstImageTimeout)
            } else if vcPending && vcElapsed >= NativeSessionDeadlinePolicy.videoControlTimeoutSeconds {
                #expect(verdict == .videoControlTimeout)
            } else {
                let expectedSilence: Int64 = phaseApproval
                    ? NativeSessionDeadlinePolicy.approvalSilenceSeconds
                    : (vcPending
                        ? NativeSessionDeadlinePolicy.videoControlTimeoutSeconds
                        : NativeSessionDeadlinePolicy.normalSilenceSeconds)
                if silenceElapsed >= expectedSilence {
                    #expect(verdict == .silenceTimeout)
                } else {
                    #expect(verdict == .ok)
                }
            }
        }
    }

    @Test func enrollmentAdoptionAndRegistrationStageMatrixChaos() throws {
        let devA = try makeDevice(address: "192.168.1.10", pinByte: 0xaa, name: "Main PC")
        let devADup = try makeDevice(address: "192.168.1.11", pinByte: 0xaa, name: "Main PC Copy")
        let invSame = try makeInvitation(address: "192.168.1.10", pinByte: 0xaa)
        let invRotatedIP = try makeInvitation(address: "100.64.9.9", pinByte: 0xaa)
        let invUnknown = try makeInvitation(address: "192.168.1.77", pinByte: 0xcc)

        // Store unavailable must never adopt or request pending register.
        let unavailable = NativeEnrollmentAdoption.resolve(
            invitation: invSame, savedDevices: [devA], storeUnavailable: true, rememberThisPC: true
        )
        #expect(!unavailable.adoptedExisting && !unavailable.shouldPendingRegister && unavailable.credential == .storeUnavailable)

        // Ambiguous duplicate cert pin must never silently choose one.
        let ambiguous = NativeEnrollmentAdoption.resolve(
            invitation: invSame, savedDevices: [devA, devADup], storeUnavailable: false, rememberThisPC: true
        )
        #expect(!ambiguous.adoptedExisting && !ambiguous.shouldPendingRegister && ambiguous.credential == .ambiguous)

        // Rotated IP adopts existing device while recording authenticated endpoint.
        let rotated = NativeEnrollmentAdoption.resolve(
            invitation: invRotatedIP, savedDevices: [devA], storeUnavailable: false, rememberThisPC: true
        )
        #expect(rotated.adoptedExisting && rotated.selectedDevice == devA)
        #expect(rotated.authenticatedEndpoint?.address == "100.64.9.9")
        #expect(rotated.credential == .authenticatedEndpoint)

        // Unknown host honors rememberThisPC flag only when true.
        let tempKeep = NativeEnrollmentAdoption.resolve(
            invitation: invUnknown, savedDevices: [devA], storeUnavailable: false, rememberThisPC: true
        )
        let tempSkip = NativeEnrollmentAdoption.resolve(
            invitation: invUnknown, savedDevices: [devA], storeUnavailable: false, rememberThisPC: false
        )
        #expect(!tempKeep.adoptedExisting && tempKeep.shouldPendingRegister)
        #expect(!tempSkip.adoptedExisting && !tempSkip.shouldPendingRegister)

        // Exhaustive registration failure stage matrix.
        let kcErr = NativeDeviceKeychainFailure(operation: .add, status: -25308)
        for comp: Bool? in [true, false, nil] {
            let remoteMsg = NativeRecoveryPolicy.registrationFailureMessage(
                stage: .remoteRegister, error: NativeFailure.transport, compensationRevoked: comp
            )
            #expect(!remoteMsg.contains("키체인"))
            let localMsg = NativeRecoveryPolicy.registrationFailureMessage(
                stage: .localWrite, error: kcErr, compensationRevoked: comp
            )
            #expect(localMsg.contains("-25308"))
            if comp == true { #expect(localMsg.contains("자동으로 해제했어요")) }
            let readbackMsg = NativeRecoveryPolicy.registrationFailureMessage(
                stage: .localReadback, error: kcErr, compensationRevoked: comp
            )
            #expect(readbackMsg.contains("-25308"))
        }
    }
}
