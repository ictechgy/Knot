// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.nio.ByteBuffer

enum class VideoControlOperation(val code: Int) { PROFILE(1), PAUSE(2), RESUME(3) }
enum class VideoControlOutcome { PREPARING, APPLIED, REJECTED, ROLLED_BACK }
enum class VideoControlReason { NONE, UNSUPPORTED, OUT_OF_POLICY, BUSY, INITIALIZATION_FAILED }
enum class VideoControlRunState { RUNNING, PAUSED }

data class VideoConfiguration(val width: Int, val height: Int, val fps: Int, val bitrate: Int) {
    val isValid: Boolean
        get() = acceptsSize(width, height) && fps in 1..60 && bitrate in BITRATES

    /** What a host accepts as an upper bound. */
    val isRequestedProfile: Boolean
        get() = (width to height) in setOf(1920 to 1080, 2560 to 1440, 3840 to 2160) && (fps == 30 || fps == 60) && bitrate in BITRATES

    fun fitsIn(bounds: VideoConfiguration): Boolean =
        width <= bounds.width && height <= bounds.height && fps <= bounds.fps && bitrate <= bounds.bitrate

    companion object {
        const val MAXIMUM_WIDTH = 3840
        const val MAXIMUM_HEIGHT = 2160
        val BITRATES = 1_000_000..40_000_000
        fun acceptsSize(width: Int, height: Int): Boolean =
            width in 16..MAXIMUM_WIDTH && height in 16..MAXIMUM_HEIGHT && width % 2 == 0 && height % 2 == 0
    }
}

/** What the host's encoder runs at after it adapted by itself. */
data class QualityStatus(val fps: Int, val bitrate: Int) {
    companion object {
        fun parse(payload: ByteArray): QualityStatus {
            demand(payload.size == 9 && payload[8] in 0..1, NativeFailure.MALFORMED)
            val bytes = ByteBuffer.wrap(payload)
            val status = QualityStatus(bytes.getInt(0), bytes.getInt(4))
            demand(status.fps in 1..60 && status.bitrate in VideoConfiguration.BITRATES, NativeFailure.MALFORMED)
            return status
        }
    }
}

data class VideoControlRequest(val operation: VideoControlOperation, val requestId: ULong, val profile: VideoConfiguration? = null) {
    init {
        val isComplete = if (operation == VideoControlOperation.PROFILE) profile?.isRequestedProfile == true else profile == null
        demand(requestId > 0uL && isComplete, NativeFailure.MALFORMED)
    }

    val packet: Packet
        get() = Packet(PacketKind.VIDEO_CONTROL, ByteBuffer.allocate(BYTES).put(1).put(operation.code.toByte()).putLong(requestId.toLong())
            .putInt(profile?.width ?: 0).putInt(profile?.height ?: 0).putInt(profile?.fps ?: 0).putInt(profile?.bitrate ?: 0).array())

    companion object { const val BYTES = 26 }
}

data class VideoControlStatus(
    val operation: VideoControlOperation, val requestId: ULong, val videoEpoch: ULong, val outcome: VideoControlOutcome,
    val reason: VideoControlReason, val state: VideoControlRunState, val actual: VideoConfiguration, val nextSequence: ULong,
) {
    /** The host starts a new encoder, and its first keyframe carries [nextSequence]. */
    val requiresReset: Boolean get() = nextSequence != 0uL

    companion object {
        const val BYTES = 45

        fun parse(payload: ByteArray): VideoControlStatus {
            demand(payload.size == BYTES && payload[0].toInt() == 1, NativeFailure.MALFORMED)
            val bytes = ByteBuffer.wrap(payload)
            fun <T : Any> named(values: List<T>, at: Int): T = values.getOrNull(payload[at].toInt()) ?: fail(NativeFailure.MALFORMED)
            val status = VideoControlStatus(
                VideoControlOperation.entries.firstOrNull { it.code == payload[1].toInt() } ?: fail(NativeFailure.MALFORMED),
                bytes.getLong(2).toULong(), bytes.getLong(10).toULong(), named(VideoControlOutcome.entries, 18),
                named(VideoControlReason.entries, 19), named(VideoControlRunState.entries, 20),
                VideoConfiguration(bytes.getInt(21), bytes.getInt(25), bytes.getInt(29), bytes.getInt(33)), bytes.getLong(37).toULong(),
            )
            val succeeds = status.outcome == VideoControlOutcome.PREPARING || status.outcome == VideoControlOutcome.APPLIED
            demand(status.requestId > 0uL && status.actual.isValid && succeeds == (status.reason == VideoControlReason.NONE) &&
                (status.outcome != VideoControlOutcome.ROLLED_BACK || status.reason == VideoControlReason.INITIALIZATION_FAILED), NativeFailure.MALFORMED)
            return status
        }
    }
}

/** The ordered reset barriers of `VideoControl.swift`, checked before anything is decoded. */
class VideoControlReceiveState {
    var epoch: ULong = 0uL
        private set
    var state = VideoControlRunState.RUNNING
        private set
    var actual: VideoConfiguration? = null
        private set
    var pending: VideoControlRequest? = null
        private set
    private var firstSequence: ULong? = null
    private var acceptedBounds: VideoConfiguration? = null
    private var lastRequestId: ULong = 0uL
    private var isPreparing = false

    internal fun start(profile: VideoConfiguration) { actual = profile; acceptedBounds = profile }

    internal fun expect(request: VideoControlRequest) {
        demand(actual != null && pending == null && firstSequence == null && lastRequestId != ULong.MAX_VALUE &&
            request.requestId > lastRequestId && (lastRequestId != 0uL || request.requestId == 1uL), NativeFailure.STATE)
        pending = request; lastRequestId = request.requestId; isPreparing = false
    }

    internal fun accept(status: VideoControlStatus, sequence: ULong) {
        val asked = pending ?: fail(NativeFailure.STATE); val running = actual ?: fail(NativeFailure.STATE)
        demand(status.requestId == asked.requestId && status.operation == asked.operation, NativeFailure.STATE)
        val isUnchanged = status.videoEpoch == epoch && status.nextSequence == 0uL && status.state == state && status.actual == running
        when (status.outcome) {
            VideoControlOutcome.PREPARING -> {
                demand(!isPreparing && isUnchanged, NativeFailure.STATE)
                isPreparing = true
                return
            }
            VideoControlOutcome.REJECTED -> demand(isUnchanged, NativeFailure.STATE)
            VideoControlOutcome.APPLIED, VideoControlOutcome.ROLLED_BACK -> change(status, asked, running, sequence)
        }
        pending = null; isPreparing = false
    }

    private fun change(status: VideoControlStatus, asked: VideoControlRequest, running: VideoConfiguration, sequence: ULong) {
        val isApplied = status.outcome == VideoControlOutcome.APPLIED
        if (isApplied && asked.profile != null) demand(status.actual.fitsIn(asked.profile), NativeFailure.STATE)
        if (status.state == VideoControlRunState.PAUSED) {
            demand(isApplied && asked.operation == VideoControlOperation.PAUSE && status.videoEpoch == epoch && status.nextSequence == 0uL &&
                status.actual == running && (state == VideoControlRunState.PAUSED || isPreparing), NativeFailure.STATE)
        } else if (status.videoEpoch == epoch) {
            demand(isApplied && state == VideoControlRunState.RUNNING && status.nextSequence == 0uL && status.actual == running &&
                asked.operation == VideoControlOperation.RESUME, NativeFailure.STATE)
        } else {
            demand(isPreparing && epoch != ULong.MAX_VALUE && status.videoEpoch == epoch + 1uL && sequence != ULong.MAX_VALUE &&
                status.nextSequence == sequence + 1uL && asked.operation != VideoControlOperation.PAUSE &&
                (isApplied || asked.operation == VideoControlOperation.PROFILE), NativeFailure.STATE)
            if (!isApplied || asked.operation == VideoControlOperation.RESUME) {
                val bounds = acceptedBounds ?: fail(NativeFailure.STATE)
                demand(status.actual.width == running.width && status.actual.height == running.height &&
                    status.actual.fps <= bounds.fps && status.actual.bitrate <= bounds.bitrate, NativeFailure.STATE)
            }
            epoch = status.videoEpoch; firstSequence = status.nextSequence
        }
        if (isApplied && asked.profile != null) acceptedBounds = asked.profile
        actual = status.actual; state = status.state
    }

    internal fun acceptQuality(fps: Int, bitrate: Int) { actual = actual?.copy(fps = fps, bitrate = bitrate) }

    internal fun acceptVideo(video: VideoPacket) {
        demand(state == VideoControlRunState.RUNNING, NativeFailure.STATE)
        val expected = firstSequence ?: return
        demand(video.sequence == expected && video.accessUnit.isIdr && video.accessUnit.sps.isNotEmpty() &&
            video.accessUnit.pps.isNotEmpty(), NativeFailure.STATE)
        firstSequence = null
    }
}
