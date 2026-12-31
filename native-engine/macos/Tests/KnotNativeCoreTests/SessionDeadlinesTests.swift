import Foundation
import Testing
import KnotNativeCore
@testable import KnotNativePreview

struct SessionDeadlinesTests {
    @Test func silenceBudgetReflectsApprovalVideoControlAndNormalStates() {
        #expect(NativeSessionDeadlinePolicy.silenceBudget(phaseIsApproval: true, videoControlPending: false) == .seconds(65))
        #expect(NativeSessionDeadlinePolicy.silenceBudget(phaseIsApproval: false, videoControlPending: true) == .seconds(30))
        #expect(NativeSessionDeadlinePolicy.silenceBudget(phaseIsApproval: false, videoControlPending: false) == .seconds(10))
    }

    @Test func approvalAndFirstImageDeadlinesEnforceExactBoundaries() {
        let t0 = ContinuousClock.now
        let okApproval = NativeSessionDeadlineInput(
            phaseIsApproval: true, phaseIsDecoding: false,
            connectedAt: t0, readyAt: t0, lastIncoming: t0 + .seconds(120),
            videoControlPending: false, videoControlPendingBegan: nil, videoControlResetBegan: nil,
            now: t0 + .seconds(124)
        )
        #expect(NativeSessionDeadlinePolicy.evaluate(okApproval) == .ok)

        let expiredApproval = NativeSessionDeadlineInput(
            phaseIsApproval: true, phaseIsDecoding: false,
            connectedAt: t0, readyAt: t0, lastIncoming: t0 + .seconds(124),
            videoControlPending: false, videoControlPendingBegan: nil, videoControlResetBegan: nil,
            now: t0 + .seconds(125)
        )
        #expect(NativeSessionDeadlinePolicy.evaluate(expiredApproval) == .approvalTimeout)

        let expiredFirstImage = NativeSessionDeadlineInput(
            phaseIsApproval: false, phaseIsDecoding: true,
            connectedAt: t0, readyAt: t0, lastIncoming: t0 + .seconds(14),
            videoControlPending: false, videoControlPendingBegan: nil, videoControlResetBegan: nil,
            now: t0 + .seconds(15)
        )
        #expect(NativeSessionDeadlinePolicy.evaluate(expiredFirstImage) == .firstImageTimeout)
    }

    @Test func videoControlAndSilenceDeadlinesEnforceExactBoundaries() {
        let t0 = ContinuousClock.now
        let pendingTimeout = NativeSessionDeadlineInput(
            phaseIsApproval: false, phaseIsDecoding: false,
            connectedAt: t0, readyAt: t0, lastIncoming: t0 + .seconds(29),
            videoControlPending: true, videoControlPendingBegan: t0, videoControlResetBegan: nil,
            now: t0 + .seconds(30)
        )
        #expect(NativeSessionDeadlinePolicy.evaluate(pendingTimeout) == .videoControlTimeout)

        let resetTimeout = NativeSessionDeadlineInput(
            phaseIsApproval: false, phaseIsDecoding: false,
            connectedAt: t0, readyAt: t0, lastIncoming: t0 + .seconds(14),
            videoControlPending: false, videoControlPendingBegan: nil, videoControlResetBegan: t0,
            now: t0 + .seconds(15)
        )
        #expect(NativeSessionDeadlinePolicy.evaluate(resetTimeout) == .videoControlResetTimeout)

        let silenceOk = NativeSessionDeadlineInput(
            phaseIsApproval: false, phaseIsDecoding: false,
            connectedAt: t0, readyAt: t0, lastIncoming: t0,
            videoControlPending: false, videoControlPendingBegan: nil, videoControlResetBegan: nil,
            now: t0 + .seconds(9)
        )
        #expect(NativeSessionDeadlinePolicy.evaluate(silenceOk) == .ok)

        let silenceExpired = NativeSessionDeadlineInput(
            phaseIsApproval: false, phaseIsDecoding: false,
            connectedAt: t0, readyAt: t0, lastIncoming: t0,
            videoControlPending: false, videoControlPendingBegan: nil, videoControlResetBegan: nil,
            now: t0 + .seconds(10)
        )
        #expect(NativeSessionDeadlinePolicy.evaluate(silenceExpired) == .silenceTimeout)
    }

    @Test @MainActor func connectionFailureOutcomeMapsTerminalCasesAndLeavesTransportNil() {
        #expect(NativeSessionDeadlinePolicy.connectionFailureOutcome(for: NativeFailure.transport, hasSelectedTrustedDevice: true) == nil)
        let pin = NativeSessionDeadlinePolicy.connectionFailureOutcome(for: NativeFailure.certificatePinMismatch, hasSelectedTrustedDevice: true)
        #expect(pin?.issue == .certificatePin && pin?.clearSelectedDevice == true)
        let trustSaved = NativeSessionDeadlinePolicy.connectionFailureOutcome(for: NativeFailure.trust, hasSelectedTrustedDevice: true)
        #expect(trustSaved?.issue == .trust && trustSaved?.message.contains("등록된 PC") == true)
    }
}
