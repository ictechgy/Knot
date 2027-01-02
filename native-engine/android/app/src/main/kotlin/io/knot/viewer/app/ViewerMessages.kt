// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.app

import io.knot.viewer.core.EnrollmentFailure
import io.knot.viewer.core.NativeFailure
import io.knot.viewer.core.SavedHost
import io.knot.viewer.core.SessionEnd
import io.knot.viewer.core.SessionNotice
import io.knot.viewer.core.ViewerPhase
import io.knot.viewer.core.ViewerSnapshot

/** What the person reads while connecting and when something ends, in the words of the iPad app. */
object ViewerMessages {
    fun progress(snapshot: ViewerSnapshot): String = when (snapshot.phase) {
        ViewerPhase.CHECKING_NUMBER -> "8자리 번호를 확인하고 있어요…"
        ViewerPhase.CONNECTING -> "보안 연결을 확인하고 있어요…"
        ViewerPhase.APPROVAL -> "호스트의 허용을 기다리고 있어요…"
        ViewerPhase.PREPARING -> "첫 화면을 준비하고 있어요…"
        ViewerPhase.RECONNECTING -> snapshot.retrySeconds?.let { "연결이 끊겼어요. ${it}초 뒤 다시 연결해요." } ?: "앱으로 돌아오면 다시 연결해요."
        ViewerPhase.IDLE, ViewerPhase.STREAMING, ViewerPhase.FAILED -> ""
    }

    fun ending(end: SessionEnd): String = when (end) {
        is SessionEnd.Refused -> refusal(end.code)
        is SessionEnd.Native -> failure(end.failure)
        is SessionEnd.Enrollment -> enrollment(end.failure)
        SessionEnd.Local.APPROVAL_TIMEOUT -> "호스트가 시간 안에 허용하지 않았어요. 다시 연결해 주세요."
        SessionEnd.Local.NO_PICTURE -> "호스트의 화면이 오지 않아 연결을 종료했어요."
        SessionEnd.Local.NO_VIDEO_CONTROL_ANSWER -> "호스트가 화질 변경에 답하지 않아 연결을 종료했어요."
        SessionEnd.Local.LEFT_APP -> "앱을 나가면서 연결을 종료했어요. 등록한 컴퓨터는 돌아오면 자동으로 다시 연결해요."
        SessionEnd.Local.UNKNOWN_HOST -> "저장된 컴퓨터를 찾지 못했어요. 새로 연결해 주세요."
        SessionEnd.Local.STORE_UNREADABLE -> "저장된 컴퓨터 목록을 읽지 못했어요. 기기 잠금을 푼 뒤 다시 열어 주세요."
        SessionEnd.Local.STORE_NOT_CHANGED -> "등록을 지우지 못했어요. 다시 시도해 주세요."
    }

    fun notice(notice: SessionNotice): String = when (notice) {
        SessionNotice.REGISTERED -> "이 컴퓨터를 등록했어요. 다음부터는 번호 없이 연결해요."
        SessionNotice.REGISTRATION_UNREADABLE -> "저장된 컴퓨터 목록을 읽지 못해 등록하지 않았어요. 이번 연결은 계속 쓸 수 있어요."
        SessionNotice.REGISTRATION_FULL -> "컴퓨터는 ${SavedHost.MAXIMUM_HOSTS}대까지 등록할 수 있어요. 이번 연결은 계속 쓸 수 있어요."
        SessionNotice.REGISTRATION_REFUSED -> "호스트가 등록을 받지 않았어요. 이번 연결은 계속 쓸 수 있어요."
        SessionNotice.REGISTRATION_NOT_SAVED -> "이 기기에 저장하지 못해 등록을 취소했어요. 이번 연결은 계속 쓸 수 있어요."
    }

    private fun refusal(code: String): String = when (code) {
        "auth", "expired" -> "번호나 연결 코드가 만료됐거나 이미 사용됐어요. 호스트에서 새로 만들어 주세요."
        "declined" -> "호스트에서 연결을 거절했어요."
        "busy" -> "호스트가 다른 연결을 처리하고 있어요."
        "capture" -> "호스트 화면을 가져올 수 없어요. 로그인과 화면 공유 상태를 확인해 주세요."
        "encoder" -> "호스트의 영상 인코더를 시작하지 못했어요."
        "input" -> "호스트가 입력을 처리하지 못해 연결을 종료했어요."
        "timeout" -> "연결 대기 시간이 지났어요."
        "protocol" -> "호스트와 앱 버전이 맞지 않아요. 두 기기의 Knot을 업데이트해 주세요."
        else -> "호스트가 연결을 종료했어요."
    }

    private fun failure(failure: NativeFailure): String = when (failure) {
        NativeFailure.TRANSPORT -> "호스트에 연결할 수 없어요. 호스트가 켜져 있고 같은 네트워크나 Tailscale에 있는지 확인해 주세요."
        NativeFailure.CERTIFICATE_PIN_MISMATCH -> "호스트의 인증서가 연결 정보와 달라 중단했어요. 호스트를 직접 확인하고 다시 등록해 주세요."
        NativeFailure.CERTIFICATE_POLICY -> "호스트의 인증서가 조건에 맞지 않아 중단했어요. 기기의 날짜를 확인하고, 호스트의 Knot을 업데이트한 뒤 다시 공유해 주세요."
        NativeFailure.TRUST -> "호스트가 이 기기의 등록을 확인하지 못했어요. 호스트에서 다시 등록해 주세요."
        NativeFailure.DECODER -> "화면을 해석하지 못해 연결을 종료했어요."
        else -> "연결 정보를 처리하지 못했어요. 두 기기의 Knot 버전을 확인해 주세요."
    }

    private fun enrollment(failure: EnrollmentFailure): String = when (failure) {
        EnrollmentFailure.INVALID_CODE, EnrollmentFailure.AUTHENTICATION -> "8자리 번호가 맞지 않아요. 호스트에 보이는 번호를 확인하고, 컴퓨터를 다시 찾아 주세요."
        EnrollmentFailure.INVALID_TARGET -> "같은 네트워크나 Tailscale의 IPv4 주소만 쓸 수 있어요."
        EnrollmentFailure.EXPIRED -> "번호가 만료됐어요. 호스트에서 새 번호를 만들고 컴퓨터를 다시 찾아 주세요."
        EnrollmentFailure.BUSY -> "호스트가 다른 연결을 처리하고 있어요. 잠시 뒤 다시 시도해 주세요."
        EnrollmentFailure.INVALID_MESSAGE -> "번호를 확인하지 못했어요. 두 기기의 Knot을 업데이트해 주세요."
        EnrollmentFailure.CANCELLED -> "연결 준비가 중단됐어요."
        EnrollmentFailure.TRANSPORT -> "번호를 확인할 컴퓨터에 닿지 못했어요. 주소와 같은 네트워크인지, 호스트에 번호가 보이는지 확인해 주세요."
    }
}
