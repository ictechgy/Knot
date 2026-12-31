// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeCore

enum NativeUpdateResumeStore {
    static let suiteName = "io.knot.native-preview"
    static let deviceKey = "updateResumeDevice"
    static let expiryKey = "updateResumeExpiry"
    static let windowSeconds: TimeInterval = 300

    @MainActor static func defaultWrite(_ id: String?, _ expiry: TimeInterval) {
        let defaults = UserDefaults(suiteName: suiteName)
        defaults?.removeObject(forKey: deviceKey)
        defaults?.removeObject(forKey: expiryKey)
        if let id {
            defaults?.set(id, forKey: deviceKey)
            defaults?.set(expiry, forKey: expiryKey)
        }
    }

    @MainActor static func defaultTake() -> (String, TimeInterval)? {
        let defaults = UserDefaults(suiteName: suiteName)
        let id = defaults?.string(forKey: deviceKey)
        let expiry = defaults?.double(forKey: expiryKey) ?? 0
        defaults?.removeObject(forKey: deviceKey)
        defaults?.removeObject(forKey: expiryKey)
        return id.map { ($0, expiry) }
    }

    static func candidate(
        recovery: NativeRegisteredRecovery?,
        active: Bool,
        hasPendingReconnect: Bool,
        authorizedDevice: SavedNativeDevice?
    ) -> SavedNativeDevice? {
        switch recovery {
        case .current: return active ? authorizedDevice : nil
        case .transient, .suspended: return hasPendingReconnect ? authorizedDevice : nil
        default: return nil
        }
    }

    static func isValidWindow(expiry: TimeInterval, now: TimeInterval) -> Bool {
        expiry > now && expiry <= now + windowSeconds
    }
}

struct NativeEnrollmentAdoptionResult {
    let selectedDevice: SavedNativeDevice?
    let authenticatedEndpoint: SavedNativeDevice?
    let credential: NativeRecoveryCredential
    let event: NativeRecoveryEvent
    let shouldPendingRegister: Bool
    let adoptedExisting: Bool
}

enum NativeEnrollmentAdoption {
    static func resolve(
        invitation: Invitation,
        savedDevices: [SavedNativeDevice],
        storeUnavailable: Bool,
        rememberThisPC: Bool
    ) -> NativeEnrollmentAdoptionResult {
        if storeUnavailable {
            return NativeEnrollmentAdoptionResult(
                selectedDevice: nil,
                authenticatedEndpoint: nil,
                credential: .storeUnavailable,
                event: .numberStoreUnavailable,
                shouldPendingRegister: false,
                adoptedExisting: false
            )
        }
        let matches = savedDevices.filter { $0.certificateSHA256 == invitation.certificateSHA256 }
        if matches.count == 1, let existing = matches.first,
           let target = try? existing.atAuthenticatedEndpoint(invitation) {
            let sameAddress = target.address == existing.address
            return NativeEnrollmentAdoptionResult(
                selectedDevice: existing,
                authenticatedEndpoint: target,
                credential: sameAddress ? .saved : .authenticatedEndpoint,
                event: sameAddress ? .numberAdoptedSaved : .numberAdoptedEndpoint,
                shouldPendingRegister: false,
                adoptedExisting: true
            )
        }
        if matches.count > 1 {
            return NativeEnrollmentAdoptionResult(
                selectedDevice: nil,
                authenticatedEndpoint: nil,
                credential: .ambiguous,
                event: .numberAmbiguous,
                shouldPendingRegister: false,
                adoptedExisting: false
            )
        }
        return NativeEnrollmentAdoptionResult(
            selectedDevice: nil,
            authenticatedEndpoint: nil,
            credential: .none,
            event: .numberTemporary,
            shouldPendingRegister: rememberThisPC,
            adoptedExisting: false
        )
    }
}

enum NativeSessionStatusFormatter {
    static func streaming(displayBehind: Bool, inputRecovery: Bool, hasSelectedTrustedDevice: Bool) -> String {
        let reception = displayBehind
            ? "Display is behind; still receiving decoded images."
            : "Receiving the host desktop."
        if inputRecovery {
            return reception + " Input paused; click the desktop to resume."
        }
        return reception + (hasSelectedTrustedDevice
            ? " Registered device; encrypted connection."
            : " Temporary trust; no saved pairing.")
    }

    static func transportFailure(hasRecoveryDevice: Bool, hasSelectedTrustedDevice: Bool) -> String {
        if hasRecoveryDevice {
            return "연결이 끊겼어요. Windows의 공유 상태와 네트워크를 확인하세요."
        }
        if hasSelectedTrustedDevice {
            return "연결이 끊겼어요. Windows의 공유 상태와 네트워크를 확인한 뒤 등록된 PC를 선택해 다시 연결하세요."
        }
        return "The network connection stopped. Check Windows sharing and the network before reconnecting."
    }

    static func disconnect(hasSelectedTrustedDevice: Bool) -> String {
        hasSelectedTrustedDevice
            ? "연결을 종료했어요. 등록된 PC를 선택하거나 새 번호로 연결하세요."
            : "Disconnected. Reconnect with a fresh invitation."
    }

    static func sleepClose(hasCandidate: Bool) -> String {
        hasCandidate
            ? "Mac이 잠자기 상태예요. 복귀하면 등록된 PC에 다시 연결해요."
            : "잠자기로 연결을 종료했어요. 새 번호로 다시 연결하세요."
    }

    static func reconnectScheduled(delaySeconds: Int64) -> String {
        "연결이 끊겼어요. \(delaySeconds)초 후 등록된 PC에 다시 연결해요. 복구될 때까지 계속 시도해요."
    }

    static let invalidViewerLabel = "Choose a viewer label of 1–64 UTF-8 bytes without control characters."
    static let ambiguousRegistration = "같은 호스트의 기존 등록을 여러 개 찾았어요. ‘내 PC’의 등록을 확인하세요. 이번 화면 연결은 유지해요."
    static let registrationLimitReached = "등록된 PC는 16대까지 저장할 수 있어요. 기존 PC 등록을 해제한 뒤 다시 시도하세요."
    static let storageLoadFailed = "등록된 PC를 읽지 못했어요. 키체인 접근을 확인하세요."
    static let storageChanged = "등록된 PC 정보가 변경되어 연결과 자동 복구를 종료했어요. ‘내 PC’를 확인하고 다시 연결하세요."
    static let storageRetryHint = "키체인 접근을 확인했어요. 자동 재연결을 등록하려면 Windows의 새 번호로 다시 연결하고 ‘내 PC로 등록’을 선택하세요."
    static let protocolApprovalUpgrade = "연결 중 화질 조절에는 Mac과 Windows 앱 모두 Native.18 이상이 필요해요. 두 앱을 업데이트한 뒤 새 번호로 연결하세요."

    static func approvalWait(numberAuthorized: Bool) -> String {
        numberAuthorized
            ? "Number verified. Preparing the host desktop…"
            : "Certificate verified. Waiting for host approval and native encoder startup…"
    }
}
