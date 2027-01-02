// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import kotlin.math.max
import kotlin.math.min

enum class ScenePhase { ACTIVE, INACTIVE, BACKGROUND }

/**
 * What the app does when Android moves it between the foreground and the background, as in
 * `MobileSessionPolicy.swift`: leaving closes the session, and only a saved host may come
 * back without being asked.
 */
class LifecycleStateMachine(autoReconnect: Boolean = true) {
    enum class Effect { RELEASE_INPUT, RESUME_INPUT, SUSPEND_AND_RELEASE_INPUT, RECONNECT_NOW }

    var phase = ScenePhase.ACTIVE
        private set

    /** The saved host to return to, and whether the background interrupted it. */
    var recoveryHostId: String? = null
        private set
    var isSuspended = false
        private set
    var autoReconnect: Boolean = autoReconnect
        set(value) { field = value; if (!value) clearRecovery() }

    /** [savedHostId] is null for a one-time invitation, which nothing can renew. */
    fun sessionStarted(savedHostId: String?) {
        recoveryHostId = savedHostId.takeIf { autoReconnect }
        isSuspended = false
    }

    /** The person disconnected, removed the host, or the host is no longer trusted. */
    fun clearRecovery() { recoveryHostId = null; isSuspended = false }

    fun enter(next: ScenePhase): Effect? {
        if (next == phase) return null
        val previous = phase
        phase = next
        return when (next) {
            ScenePhase.INACTIVE -> if (previous == ScenePhase.ACTIVE) Effect.RELEASE_INPUT else null // Otherwise on the way back.
            ScenePhase.BACKGROUND -> {
                isSuspended = recoveryHostId != null
                Effect.SUSPEND_AND_RELEASE_INPUT
            }
            ScenePhase.ACTIVE -> {
                val returns = isSuspended
                isSuspended = false
                if (returns) Effect.RECONNECT_NOW else Effect.RESUME_INPUT
            }
        }
    }
}

/** The same waiting times as the Mac viewer. */
object SessionDeadlines {
    const val APPROVAL_SECONDS = 125
    const val FIRST_IMAGE_SECONDS = 15
    const val VIDEO_CONTROL_SECONDS = 30
    const val APPROVAL_SILENCE_SECONDS = 65
    const val SILENCE_SECONDS = 10
    const val HEARTBEAT_SECONDS = 2
    val reconnectDelays = listOf(1, 2, 4, 8, 16, 30)

    fun silenceMilliseconds(awaitingApproval: Boolean, videoControlPending: Boolean): Long = 1000L * when {
        awaitingApproval -> APPROVAL_SILENCE_SECONDS
        videoControlPending -> VIDEO_CONTROL_SECONDS
        else -> SILENCE_SECONDS
    }
    fun reconnectDelaySeconds(attempt: Int): Int = reconnectDelays[attempt.coerceIn(reconnectDelays.indices)]
}

/** What Android says about the network the app uses. */
data class NetworkPath(
    val isUsable: Boolean = true, val usesCellular: Boolean = false, val isMetered: Boolean = false, val isConstrained: Boolean = false,
)

enum class NetworkClass(val recommended: VideoConfiguration) {
    LAN_WIFI(VideoConfiguration(1920, 1080, 60, 18_000_000)),
    TAILSCALE_WIFI(VideoConfiguration(1920, 1080, 30, 10_000_000)),
    CELLULAR_5G(VideoConfiguration(1280, 720, 30, 4_000_000)),
    CONSTRAINED(VideoConfiguration(1280, 720, 30, 4_000_000));

    /**
     * What may go on the wire. Hosts accept only 1080p, 1440p or 4K as the upper bound,
     * so 720p is asked for as 1080p at the 720p frame rate and bitrate.
     */
    val requestedProfile: VideoConfiguration
        get() = recommended.copy(width = max(1920, recommended.width), height = max(1080, recommended.height))

    companion object {
        /** Data Saver wins over everything, and a hotspot counts as cellular. */
        fun classify(hostAddress: String, path: NetworkPath): NetworkClass = when {
            path.isConstrained -> CONSTRAINED
            path.usesCellular || path.isMetered -> CELLULAR_5G
            hostAddress.startsWith("100.") -> TAILSCALE_WIFI
            else -> LAN_WIFI
        }
    }
}

/**
 * Decides when to ask the host for another profile: one request at a time, no more often
 * than the host allows, and never the same refused profile again.
 */
class BandwidthAdapter {
    var pending: VideoControlRequest? = null
        private set
    private var ceiling: VideoConfiguration? = null
    private var settled: VideoConfiguration? = null
    private var lastRequestId: ULong = 0uL
    private var notBefore: Long? = null

    /**
     * The first [actual] is what the person at the host chose to share, so no later
     * network ever asks for more frames or more bits than that.
     */
    fun request(network: NetworkClass, actual: VideoConfiguration, now: Long): VideoControlRequest? {
        val start = ceiling ?: actual.also { ceiling = it }
        val wanted = network.requestedProfile
        val target = wanted.copy(fps = if (start.fps > 30) wanted.fps else 30, bitrate = min(start.bitrate, wanted.bitrate))
        if (pending != null || target == settled || notBefore.let { it != null && now < it }) return null
        if (settled == null && actual.fitsIn(target)) return null
        lastRequestId++
        return VideoControlRequest(VideoControlOperation.PROFILE, lastRequestId, target).also { pending = it }
    }

    /** The session already checked this status against the request it answers. */
    fun accept(status: VideoControlStatus, now: Long) {
        val asked = pending ?: return
        if (status.requestId != asked.requestId || status.outcome == VideoControlOutcome.PREPARING) return
        pending = null; notBefore = now + COOLDOWN_MILLISECONDS
        if (status.reason != VideoControlReason.BUSY) settled = asked.profile
    }

    companion object { const val COOLDOWN_MILLISECONDS = 2000L }
}
