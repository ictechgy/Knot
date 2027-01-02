// SPDX-License-Identifier: GPL-3.0-only
import KnotNativeCore

/// What the person reads when something ends or goes wrong.
enum IOSViewerMessages {
    static let registered = "이 컴퓨터를 등록했어요. 다음부터는 번호 없이 연결해요."

    static func ending(_ error: any Error) -> String {
        (error as? EnrollmentFailure).map(enrollment) ?? failure(error as? NativeFailure)
    }
    static func refusal(_ code: String) -> String {
        switch code {
        case "auth", "expired": "번호나 연결 코드가 만료됐거나 이미 사용됐어요. 호스트에서 새로 만들어 주세요."
        case "declined": "호스트에서 연결을 거절했어요."
        case "busy": "호스트가 다른 연결을 처리하고 있어요."
        case "capture": "호스트 화면을 가져올 수 없어요. 로그인과 화면 공유 상태를 확인해 주세요."
        case "encoder": "호스트의 영상 인코더를 시작하지 못했어요."
        case "input": "호스트가 입력을 처리하지 못해 연결을 종료했어요."
        case "timeout": "연결 대기 시간이 지났어요."
        case "protocol": "호스트와 앱 버전이 맞지 않아요. 두 기기의 Knot을 업데이트해 주세요."
        default: "호스트가 연결을 종료했어요."
        }
    }
    private static func failure(_ failure: NativeFailure?) -> String {
        switch failure {
        case .transport: "호스트에 연결할 수 없어요. 같은 네트워크인지, 설정의 로컬 네트워크 권한이 켜져 있는지 확인해 주세요."
        case .certificatePinMismatch: "호스트의 인증서가 연결 정보와 달라 중단했어요. 호스트를 직접 확인하고 다시 등록해 주세요."
        case .certificatePolicy: "iOS가 호스트의 인증서를 허용하지 않았어요. 호스트의 Knot을 업데이트한 뒤 다시 공유해 주세요."
        case .trust: "호스트가 이 기기의 등록을 확인하지 못했어요. 호스트에서 다시 등록해 주세요."
        case .decoder: "화면을 해석하지 못해 연결을 종료했어요."
        default: "연결 정보를 처리하지 못했어요. 두 기기의 Knot 버전을 확인해 주세요."
        }
    }
    private static func enrollment(_ failure: EnrollmentFailure) -> String {
        switch failure {
        case .invalidCode, .authentication: "8자리 번호가 맞지 않아요. 호스트에 보이는 번호를 확인하고, 컴퓨터를 다시 찾아 주세요."
        case .invalidTarget: "같은 네트워크나 Tailscale의 IPv4 주소만 쓸 수 있어요."
        case .expired: "번호가 만료됐어요. 호스트에서 새 번호를 만들고 컴퓨터를 다시 찾아 주세요."
        case .busy: "호스트가 다른 연결을 처리하고 있어요. 잠시 뒤 다시 시도해 주세요."
        case .invalidMessage: "번호를 확인하지 못했어요. 두 기기의 Knot을 업데이트해 주세요."
        case .cancelled: "연결 준비가 중단됐어요."
        case .transport: "번호를 확인할 컴퓨터에 닿지 못했어요. 주소와 같은 네트워크인지, 호스트에 번호가 보이는지, 로컬 네트워크 권한이 켜져 있는지 확인해 주세요."
        }
    }
    static func registration(_ error: any Error) -> String {
        switch error as? IOSHostRegistrar.Failure {
        case .unreadable: "저장된 컴퓨터 목록을 읽지 못해 등록하지 않았어요. 이번 연결은 계속 쓸 수 있어요."
        case .full: "컴퓨터는 \(IOSTrustedStore.maximumHosts)대까지 등록할 수 있어요. 이번 연결은 계속 쓸 수 있어요."
        case .notSaved: "이 기기에 저장하지 못해 등록을 취소했어요. 이번 연결은 계속 쓸 수 있어요."
        default: "호스트가 등록을 받지 않았어요. 이번 연결은 계속 쓸 수 있어요."
        }
    }
}
