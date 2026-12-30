import Foundation
import KnotNativeCore

/// Pure value-type recovery authority, backoff, and registration stage policy.
/// Zero UI, timers, network, or Keychain dependencies.
enum NativeRegisteredRecovery: Equatable, Sendable {
    case current(SavedNativeDevice)
    case transient(SavedNativeDevice)
    case suspended(SavedNativeDevice)

    var device: SavedNativeDevice {
        switch self {
        case .current(let device), .transient(let device), .suspended(let device):
            return device
        }
    }

    var intent: NativeRecoveryIntent {
        switch self {
        case .current: return .current
        case .transient: return .transient
        case .suspended: return .suspended
        }
    }

    var isRecovering: Bool {
        switch self {
        case .transient, .suspended: return true
        case .current: return false
        }
    }
}

enum NativeRegistrationFailureStage: String, Equatable, Sendable {
    case prepareLocal
    case remoteRegister
    case localWrite
    case localReadback
}

enum NativeRecoveryPolicy {
    /// Saturating backoff sequence in seconds for registered-device reconnects.
    static let delays: [Int64] = [1, 2, 4, 8, 16, 30]

    static func nextBackoff(attempt: Int) -> (delaySeconds: Int64, nextAttempt: Int) {
        let clamped = max(0, attempt)
        let delay = delays[min(clamped, delays.count - 1)]
        return (delay, min(clamped + 1, delays.count))
    }

    static func authorizedDevice(
        autoReconnect: Bool,
        recovery: NativeRegisteredRecovery?,
        selected: SavedNativeDevice?,
        authenticatedEndpoint: SavedNativeDevice?,
        savedDevices: [SavedNativeDevice]
    ) -> SavedNativeDevice? {
        guard autoReconnect,
              let authorization = recovery?.device,
              selected == authorization,
              savedDevices.contains(authorization) else { return nil }
        let target = authenticatedEndpoint ?? authorization
        guard target.hasSameCredential(as: authorization) else { return nil }
        return target
    }

    static func sleepCandidate(
        recovery: NativeRegisteredRecovery?,
        active: Bool,
        wakeScheduled: Bool,
        authorizedDevice: SavedNativeDevice?
    ) -> SavedNativeDevice? {
        switch recovery {
        case .current: return active ? authorizedDevice : nil
        case .transient: return authorizedDevice
        case .suspended: return wakeScheduled ? authorizedDevice : nil
        case nil: return nil
        }
    }

    static func shouldRetryHostError(phaseIsApproval: Bool, hasRecoveryDevice: Bool, code: String) -> Bool {
        phaseIsApproval && hasRecoveryDevice && (code == "timeout" || code == "busy")
    }

    static func issue(forHostErrorCode code: String) -> NativeConnectionIssue {
        switch code {
        case "timeout": return .hostTimeout
        case "busy": return .hostBusy
        case "auth", "expired", "declined": return .hostAuth
        case "capture": return .hostCapture
        case "display", "device": return .hostDisplay
        case "encoder": return .hostEncoder
        case "input", "input-rate": return .hostInput
        case "protocol": return .hostProtocol
        default: return .hostFailure
        }
    }

    static func storageFailureMessage(_ error: Error, prefix: String) -> String {
        if let failure = error as? NativeDeviceKeychainFailure {
            return prefix + " 키체인 오류 \(failure.status). ‘키체인 접근 허용’을 누르고 지속 접근은 macOS의 ‘항상 허용’을 확인하세요."
        }
        return prefix + " 키체인 접근을 확인하세요."
    }

    static func registrationFailureMessage(
        stage: NativeRegistrationFailureStage,
        error: Error,
        compensationRevoked: Bool? = nil
    ) -> String {
        switch stage {
        case .prepareLocal:
            return storageFailureMessage(
                error,
                prefix: "PC 등록을 준비하지 못했어요. 화면 연결은 계속되지만 자동 재연결은 준비되지 않았어요."
            )
        case .remoteRegister:
            return "화면은 연결됐지만 Windows에서 PC 등록을 완료하지 못했어요. 자동 재연결은 준비되지 않았어요. Windows의 공유 상태와 등록 기기 수(최대 16대)를 확인해주세요."
        case .localWrite, .localReadback:
            let tail: String
            switch compensationRevoked {
            case true:
                tail = " Windows의 임시 등록은 자동으로 해제했어요."
            case false:
                tail = " Windows의 등록 기기를 확인해 필요 시 해제해주세요."
            case nil:
                tail = " Windows의 등록 기기를 확인해주세요."
            }
            return storageFailureMessage(
                error,
                prefix: "화면은 연결됐지만 PC 등록을 저장하지 못했어요. 자동 재연결은 준비되지 않았어요." + tail
            )
        }
    }
}
