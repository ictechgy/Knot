// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeCore

/// Presentation context deliberately contains no invitation token.
struct NativeTarget: Equatable, Sendable {
    let address: String
    let port: UInt16
    let pin: String
}

struct NativeHelpStep: Identifiable, Equatable, Sendable {
    let number: Int
    let title: String
    let detail: String
    var id: Int { number }
}

struct NativeAudioControlPresentation: Equatable, Sendable {
    let title: String
    let symbol: String
    let guidance: String
    let isEnabled: Bool
}

enum NativePreviewPresentation {
    static let helpSteps: [NativeHelpStep] = [
        NativeHelpStep(
            number: 1,
            title: "Windows에서 화면 공유 시작",
            detail: "Knot Native Preview의 ‘화면 공유 시작’을 누르면 8자리 연결 번호가 표시돼요."
        ),
        NativeHelpStep(
            number: 2,
            title: "Mac에서 PC 찾고 선택하기",
            detail: "주변 PC를 찾거나 LAN/Tailscale IPv4 주소로 찾아주세요. 표시 이름과 주소만으로 기기를 신뢰하지 않아요."
        ),
        NativeHelpStep(
            number: 3,
            title: "8자리 번호로 연결하기",
            detail: "Windows에 표시된 번호를 입력하면 연결 정보를 확인한 뒤 화면을 준비해요. Windows에서 다시 승인할 필요는 없어요."
        ),
    ]

    static let helpNoticeParagraphs: [String] = [
        "로그인된 Windows 11의 기본 SDR 가로 화면과 하드웨어 H.264 인코더가 필요해요. Mac은 Apple Silicon · macOS 26 이상을 지원해요.",
        "연결 중 ‘파일’에서 파일·폴더를 주고받으세요. Finder 항목을 원격 화면에 놓으면 Windows 공유 폴더로 복사돼요. Windows 탐색기 항목은 버튼을 누른 채 화면 밖 Finder로 끌어오세요. Mac 쪽 아이콘이 나타난 뒤 놓으면 돼요. 목록의 ‘받기’도 사용할 수 있어요. 원본과 기존 파일은 유지하며 앱 패키지·링크·클립보드 동기화는 지원하지 않아요.",
        "Windows에서 공유 시작 전에 ‘Windows 재생 소리 포함’을 켜면 이 Mac에서 소리를 들을 수 있어요. 마이크는 공유하지 않아요. 연결 제어의 스피커 버튼으로 음소거할 수 있어요.",
        "무모니터·잠금/UAC 화면·HDR·다중 모니터는 아직 지원하지 않아요. 자동 업데이트는 서명된 공개 배포 피드 구성 후 사용할 수 있어요.",
        "8자리 번호는 2분·1회용이며 실패 횟수가 제한돼요. 내 PC로 등록하면 키체인에 기기 자격 증명을 저장하고 다음에는 새 인증으로 접속해요. 등록하지 않은 기기는 새 번호가 필요해요. 긴 코드는 지문 확인과 Windows의 별도 승인이 필요한 호환 모드예요.",
        "기본 Mac 입력기로 한글·영문을 입력해요. 한/영 전환은 Caps Lock 등 이 Mac에 설정된 키를 그대로 사용하세요. 일반적인 Windows 복사·붙여넣기는 Control+C/V를 사용해요. 물리 키 입력에서 Command는 Windows 키에 해당해요.",
    ]

    @MainActor static func phaseTitle(
        sessionPhase: SessionModel.Phase,
        hasPendingReconnect: Bool,
        numberAuthorized: Bool,
        active: Bool,
        enrollmentPhase: EnrollmentModel.Phase,
        enrollmentBusy: Bool
    ) -> String {
        if hasPendingReconnect { return "재연결 준비 중" }
        if sessionPhase == .approval, numberAuthorized { return "화면 준비 중" }
        if !active, enrollmentBusy { return enrollmentPhase == .discovering ? "PC 찾는 중" : "번호 확인 중" }
        if !active, enrollmentPhase == .failed { return "연결 확인 필요" }
        return NativeCopy.phase(sessionPhase)
    }

    static func connectionStep(hasSelected: Bool, hasCandidates: Bool) -> Int {
        hasSelected ? 3 : hasCandidates ? 2 : 1
    }

    static func discoveryTitle(enrollmentPhase: EnrollmentModel.Phase, hasCandidates: Bool, hasSearched: Bool) -> String {
        if enrollmentPhase == .discovering { return "주변 Windows PC를 찾고 있어요" }
        if hasCandidates { return "연결할 Windows PC를 선택하세요" }
        if enrollmentPhase == .failed { return "연결 준비를 확인해주세요" }
        return hasSearched ? "공유 중인 PC가 보이지 않아요" : "먼저 Windows에서 공유를 시작하세요"
    }

    static func audioControl(state: NativeAudioSessionState, muted: Bool, status: String) -> NativeAudioControlPresentation {
        let title: String
        let symbol: String
        switch state {
        case .idle:
            title = "소리 준비 중"; symbol = "clock"
        case .connecting:
            title = "소리 연결 중"; symbol = "clock"
        case .playing:
            title = muted ? "소리 켜기" : "음소거"
            symbol = muted ? "speaker.slash" : "speaker.wave.2"
        case .unavailable:
            title = "소리 다시 연결"; symbol = "arrow.clockwise"
        case .stopped:
            title = "소리 꺼짐"; symbol = "speaker.slash"
        }
        let guidance = state == .unavailable
            ? "눌러서 Windows 소리만 다시 연결해요. Windows에서 ‘Windows 재생 소리 포함 · 마이크 제외’를 켜고 직접 공유를 시작했는지 확인해주세요. 두 앱을 최신 버전으로 업데이트하고 Windows 방화벽에서 Knot의 개인 네트워크 연결도 허용해주세요."
            : status
        return NativeAudioControlPresentation(
            title: title, symbol: symbol, guidance: guidance,
            isEnabled: state == .playing || state == .unavailable
        )
    }
}
