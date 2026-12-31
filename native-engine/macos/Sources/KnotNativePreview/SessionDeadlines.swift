import Foundation
import KnotNativeCore

/// Pure value-type deadline, silence-budget, and connection-failure policy for Mac sessions.
/// Zero UI, timers, network, or Keychain dependencies.
enum NativeSessionDeadlineVerdict: Equatable, Sendable {
    case ok
    case approvalTimeout
    case firstImageTimeout
    case videoControlTimeout
    case videoControlResetTimeout
    case silenceTimeout
}

struct NativeSessionDeadlineInput: Sendable {
    let phaseIsApproval: Bool
    let phaseIsDecoding: Bool
    let connectedAt: ContinuousClock.Instant
    let readyAt: ContinuousClock.Instant
    let lastIncoming: ContinuousClock.Instant
    let videoControlPending: Bool
    let videoControlPendingBegan: ContinuousClock.Instant?
    let videoControlResetBegan: ContinuousClock.Instant?
    let now: ContinuousClock.Instant
}

enum NativeSessionDeadlinePolicy {
    static let approvalTimeoutSeconds: Int64 = 125
    static let firstImageTimeoutSeconds: Int64 = 15
    static let videoControlTimeoutSeconds: Int64 = 30
    static let videoControlResetTimeoutSeconds: Int64 = 15
    static let approvalSilenceSeconds: Int64 = 65
    static let normalSilenceSeconds: Int64 = 10

    static func silenceBudget(phaseIsApproval: Bool, videoControlPending: Bool) -> Duration {
        phaseIsApproval
            ? .seconds(approvalSilenceSeconds)
            : videoControlPending
                ? .seconds(videoControlTimeoutSeconds)
                : .seconds(normalSilenceSeconds)
    }

    static func evaluate(_ input: NativeSessionDeadlineInput) -> NativeSessionDeadlineVerdict {
        if input.phaseIsApproval && input.now - input.connectedAt >= .seconds(approvalTimeoutSeconds) {
            return .approvalTimeout
        }
        if input.phaseIsDecoding && input.now - input.readyAt >= .seconds(firstImageTimeoutSeconds) {
            return .firstImageTimeout
        }
        if let pendingBegan = input.videoControlPendingBegan,
           input.now - pendingBegan >= .seconds(videoControlTimeoutSeconds) {
            return .videoControlTimeout
        }
        if let resetBegan = input.videoControlResetBegan,
           input.now - resetBegan >= .seconds(videoControlResetTimeoutSeconds) {
            return .videoControlResetTimeout
        }
        let silence = silenceBudget(
            phaseIsApproval: input.phaseIsApproval,
            videoControlPending: input.videoControlPending
        )
        if input.now - input.lastIncoming >= silence {
            return .silenceTimeout
        }
        return .ok
    }

    static func terminalFailure(for verdict: NativeSessionDeadlineVerdict) -> (issue: NativeConnectionIssue, message: String)? {
        switch verdict {
        case .approvalTimeout:
            return (.approvalDeadline, "The peer or host approval timed out. Create a new invitation.")
        case .firstImageTimeout:
            return (.firstImageDeadline, "The first decoded image did not arrive. Create a new invitation.")
        case .videoControlTimeout:
            return (.protocolFailure, "화면 변경 응답이 30초 안에 도착하지 않았어요. 새 연결로 다시 시도하세요.")
        case .videoControlResetTimeout:
            return (.firstImageDeadline, "변경된 화면의 첫 이미지가 15초 안에 도착하지 않았어요. 새 연결로 다시 시도하세요.")
        case .ok, .silenceTimeout:
            return nil
        }
    }

    @MainActor
    static func connectionFailureOutcome(
        for error: any Error,
        hasSelectedTrustedDevice: Bool
    ) -> (issue: NativeConnectionIssue, message: String, clearSelectedDevice: Bool)? {
        switch error as? NativeFailure {
        case .transport:
            return nil
        case .certificatePinMismatch:
            return (.certificatePin, NativeCopy.certificatePinMismatchGuidance, true)
        case .certificatePolicy:
            return (.certificatePolicy, NativeCopy.certificatePolicyGuidance, false)
        case .trust:
            let msg = hasSelectedTrustedDevice
                ? "등록된 PC의 연결 권한을 확인하지 못했어요. 기존 등록을 확인하고 필요하면 이 Mac의 등록을 해제한 뒤 새 번호로 직접 등록하세요."
                : "Invitation was rejected or expired. Create a new invitation."
            return (.trust, msg, false)
        case .decoder:
            return (.decoder, "The native decoder stopped. Create a new invitation to reconnect.", false)
        default:
            let msg = hasSelectedTrustedDevice
                ? "등록된 PC의 화면 연결 정보를 처리하지 못했어요. 두 기기의 앱 버전과 Windows 공유 상태를 확인하고 ‘내 PC’에서 다시 연결하세요."
                : "Connection ended or validation failed. Ask the host for a new invitation."
            return (.protocolFailure, msg, false)
        }
    }
}
