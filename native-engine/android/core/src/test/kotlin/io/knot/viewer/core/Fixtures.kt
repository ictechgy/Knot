// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.nio.ByteBuffer

// Synthetic values shared by the tests. None belongs to a person or a computer.
internal fun token(seed: Int): String = Invitation.encodeBase64Url(ByteArray(32) { seed.toByte() })

internal fun invitationText(
    address: String = "192.168.0.20", port: Int = 48631, pin: String = "ab".repeat(32), token: String = token(5), version: Int = 1,
): String = "knot-native:v1:" + Invitation.encodeBase64Url(StrictJson.encode(
    mapOf("v" to version, "address" to address, "port" to port, "certificateSHA256" to pin, "token" to token)))

internal const val macCapabilities = ""","capabilitiesVersion":1,"hostOS":"macos","hostCodecs":"h264","pointerModes":"absolute""""

internal fun readyJson(extra: String = ""): ByteArray =
    """{"v":1,"codec":"h264-annexb","width":1920,"height":1080,"fps":60,"bitrate":18000000,"hardwareEncoder":true$extra}""".toByteArray()

/** Answers a profile request the way a host lays it out. */
internal fun controlStatus(request: Long, epoch: Long, outcome: Int, reason: Int, actual: VideoConfiguration, next: Long): ByteArray =
    ByteBuffer.allocate(VideoControlStatus.BYTES).put(1).put(1).putLong(request).putLong(epoch).put(outcome.toByte()).put(reason.toByte()).put(0)
        .putInt(actual.width).putInt(actual.height).putInt(actual.fps).putInt(actual.bitrate).putLong(next).array()
