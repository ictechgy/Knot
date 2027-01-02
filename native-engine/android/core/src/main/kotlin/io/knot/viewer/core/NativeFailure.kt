// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.io.IOException

enum class NativeFailure {
    MALFORMED, OVERSIZED, UNSUPPORTED, STATE, SATURATED, TRANSPORT, TRUST, DECODER,
    CERTIFICATE_PIN_MISMATCH, CERTIFICATE_POLICY,
}

/** Carries a reason and never a secret, an address or a peer's text. */
open class NativeException(val failure: NativeFailure) : IOException(failure.name)

/** The peer is not the pinned host. It always arrives before anything was sent to it. */
class CertificatePinMismatchException : NativeException(NativeFailure.CERTIFICATE_PIN_MISMATCH)

/** The pinned host answered that it is locked or serving someone else. Worth another try later. */
class HostBusyException : NativeException(NativeFailure.TRANSPORT)

enum class EnrollmentFailure { INVALID_CODE, INVALID_TARGET, INVALID_MESSAGE, AUTHENTICATION, EXPIRED, BUSY, TRANSPORT, CANCELLED }

class EnrollmentException(val failure: EnrollmentFailure) : IOException(failure.name)

/** What the host answered instead of a picture, one of [ReceiveState.hostErrorCodes]. */
class HostRefusalException(val code: String) : IOException("host refused: $code")

internal fun fail(failure: NativeFailure): Nothing = throw NativeException(failure)

internal fun demand(condition: Boolean, failure: NativeFailure) {
    if (!condition) fail(failure)
}
