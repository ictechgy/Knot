// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.io.IOException

enum class ViewerPhase {
    IDLE, CONNECTING, CHECKING_NUMBER, APPROVAL, PREPARING, STREAMING, RECONNECTING, FAILED;

    /** There is a connection that the host has heard of. */
    val isConnected: Boolean get() = this == APPROVAL || this == PREPARING || this == STREAMING
    val isBusy: Boolean get() = this != IDLE && this != FAILED
}

/** Why a session ended. The app turns it into a sentence. */
sealed interface SessionEnd {
    data class Native(val failure: NativeFailure) : SessionEnd
    data class Enrollment(val failure: EnrollmentFailure) : SessionEnd
    data class Refused(val code: String) : SessionEnd
    enum class Local : SessionEnd { APPROVAL_TIMEOUT, NO_PICTURE, NO_VIDEO_CONTROL_ANSWER, LEFT_APP, UNKNOWN_HOST, STORE_UNREADABLE, STORE_NOT_CHANGED }

    companion object {
        fun of(error: IOException): SessionEnd = when (error) {
            is HostRefusalException -> Refused(error.code)
            is EnrollmentException -> Enrollment(error.failure)
            is NativeException -> Native(error.failure)
            else -> Native(NativeFailure.TRANSPORT)
        }
    }
}

enum class SessionNotice { REGISTERED, REGISTRATION_UNREADABLE, REGISTRATION_FULL, REGISTRATION_REFUSED, REGISTRATION_NOT_SAVED }

/** Everything the app shows, as one immutable value. */
data class ViewerSnapshot(
    val phase: ViewerPhase = ViewerPhase.IDLE,
    val end: SessionEnd? = null,
    /** Something that does not stop the picture. */
    val notice: SessionNotice? = null,
    /** How long until the next try while reconnecting. Null while the app is away. */
    val retrySeconds: Int? = null,
    /** The certificate of the host being connected to. */
    val fingerprint: String? = null,
    val savedHosts: List<SavedHost> = emptyList(),
    val videoWidth: Int = 1920,
    val videoHeight: Int = 1080,
    val hostOs: HostOs? = null,
    val isInputPaused: Boolean = false,
)
