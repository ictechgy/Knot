// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.io.IOException

/**
 * The sole writer of a connection: one packet at a time, at most 500 a second, and a
 * heartbeat every two seconds. Motion that arrives while it waits collapses into the newest
 * position. [onTick] runs here a few times a second, and never while this object is locked.
 */
internal class SessionWriter(
    private val channel: NativeChannel, private val state: ReceiveState, private val now: () -> Long,
    private val onTick: () -> Unit, private val onFailure: (IOException) -> Unit,
) {
    private val gate = Object()
    private val buffer = InputBuffer()
    private var control: VideoControlRequest? = null
    private var lastHeartbeat = now()
    private var isFinishing = false

    val needsRecovery: Boolean get() = synchronized(gate) { buffer.needsRecovery }

    fun start() { Thread(::run, "knot-writer").apply { isDaemon = true; start() } }

    /** False when it was not taken. An overflow also drops what waits and releases everything on the host. */
    fun offer(packet: Packet): Boolean = locked {
        try { buffer.append(packet); true } catch (_: NativeException) { false }
    }
    /** The host lets go of all input while it changes encoders, so what waits is dropped as well. */
    fun offer(request: VideoControlRequest) = locked {
        buffer.revoke(); buffer.recover()
        buffer.append(request.packet)
        control = request
    }
    fun releaseInput() = locked { buffer.revoke() }
    fun recoverInput() = locked { buffer.recover() }

    /** Sends one last release and then calls [onFinished], after [FINISH_MILLISECONDS] at the latest. */
    fun finish(onFinished: () -> Unit) {
        Watchdog.after(FINISH_MILLISECONDS, onFinished)
        locked { buffer.revoke(); isFinishing = true; finished = onFinished }
    }
    private var finished: (() -> Unit)? = null

    private fun run() {
        try {
            while (true) {
                val packet = next()
                if (packet == null && synchronized(gate) { isFinishing }) break
                onTick()
                if (packet == null) continue
                if (packet.kind == PacketKind.VIDEO_CONTROL) synchronized(gate) { control }?.let(state::expect)
                channel.send(packet)
                if (packet.kind == PacketKind.HEARTBEAT) synchronized(gate) { lastHeartbeat = now() }
                Thread.sleep(PACE_MILLISECONDS)
            }
        } catch (error: IOException) {
            onFailure(error)
        }
        synchronized(gate) { finished }?.invoke()
    }

    /** Null after a short wait without anything to send. */
    private fun next(): Packet? = synchronized(gate) {
        if (buffer.isEmpty && !isFinishing) {
            val untilHeartbeat = lastHeartbeat + HEARTBEAT_MILLISECONDS - now()
            if (untilHeartbeat > 0) gate.wait(minOf(untilHeartbeat, TICK_MILLISECONDS))
        }
        if (!isFinishing && now() - lastHeartbeat >= HEARTBEAT_MILLISECONDS) InputEncoder.heartbeat else buffer.pop()
    }

    private fun <T> locked(body: () -> T): T = synchronized(gate) { body().also { gate.notifyAll() } }

    companion object {
        private const val HEARTBEAT_MILLISECONDS = SessionDeadlines.HEARTBEAT_SECONDS * 1000L
        private const val TICK_MILLISECONDS = 250L
        private const val PACE_MILLISECONDS = 2L
        const val FINISH_MILLISECONDS = 300L
    }
}
