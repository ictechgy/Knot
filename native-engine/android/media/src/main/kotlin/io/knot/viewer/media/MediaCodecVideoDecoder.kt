// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.media

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.view.Surface
import io.knot.viewer.core.AccessUnit
import io.knot.viewer.core.NativeException
import io.knot.viewer.core.NativeFailure
import io.knot.viewer.core.VideoFrameSink
import java.io.IOException
import java.nio.ByteBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/**
 * Decodes H.264 in hardware, straight onto a [Surface], and shows every picture the moment
 * it is ready. A codec lives from one keyframe to the next interruption: whatever goes
 * wrong, it is thrown away and the next keyframe (hosts send one every two seconds)
 * starts a new one. The surface and the stream may come and go in any order.
 */
class MediaCodecVideoDecoder : VideoFrameSink {
    /** One codec and the callbacks that belong to it. Callbacks of an older one change nothing. */
    private class Decoder(val codec: MediaCodec) : MediaCodec.Callback() {
        val freeInputs = LinkedBlockingQueue<Int>()
        val firstPicture = CountDownLatch(1)
        @Volatile var hasFailed = false

        override fun onInputBufferAvailable(codec: MediaCodec, index: Int) { freeInputs += index }

        override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
            try {
                codec.releaseOutputBuffer(index, true)
                firstPicture.countDown()
            } catch (_: IllegalStateException) {
                wakeFailed() // Released, or its surface went away, while this was on its way.
            }
        }
        override fun onError(codec: MediaCodec, error: MediaCodec.CodecException) = wakeFailed()
        override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) = Unit

        private fun wakeFailed() { hasFailed = true; freeInputs += NO_BUFFER }

        fun release() {
            wakeFailed()
            try { codec.stop() } catch (_: IllegalStateException) { }
            codec.release()
        }
    }

    private val gate = Any()
    private var callbacks: HandlerThread? = null
    private var surface: Surface? = null
    private var size: Pair<Int, Int>? = null
    private var decoder: Decoder? = null
    private var failures = 0
    private var lastTimestamp = 0L

    /** The view has a surface. Pictures begin with the next keyframe. */
    fun attach(next: Surface) = synchronized(gate) {
        if (surface === next) return@synchronized
        drop()
        surface = next
    }

    /** The view is about to lose its surface, so nothing may draw on it after this returns. */
    fun detach() = synchronized(gate) { drop(); surface = null }

    override fun prepare(width: Int, height: Int) = synchronized(gate) {
        drop()
        size = Pair(width, height); failures = 0
    }

    /** Forgets every queued picture and waits for the next keyframe of the same stream. */
    fun flush() = synchronized(gate) { drop() }

    override fun suspend() = synchronized(gate) { drop(); size = null }

    /** Final: also ends the callback thread. */
    fun release() = synchronized(gate) {
        drop()
        size = null; surface = null
        callbacks?.quitSafely(); callbacks = null
    }

    /**
     * Hands one unit to the codec. It waits for a free input buffer for a bounded time, which
     * slows the host down through TCP, but never while it holds the lock. The first picture
     * counts as shown only after the codec released it to the surface.
     */
    override fun show(unit: AccessUnit): VideoFrameSink.Outcome {
        val current = synchronized(gate) { usable(unit) } ?: return VideoFrameSink.Outcome.WAITING_FOR_KEYFRAME
        val index = current.freeInputs.poll(INPUT_MILLISECONDS, TimeUnit.MILLISECONDS) ?: NO_BUFFER
        val isQueued = synchronized(gate) {
            when {
                decoder !== current -> return VideoFrameSink.Outcome.WAITING_FOR_KEYFRAME // Interrupted meanwhile.
                index != NO_BUFFER && !current.hasFailed && queue(current, index, unit) -> true
                else -> { failed(); false }
            }
        }
        if (!isQueued) return VideoFrameSink.Outcome.WAITING_FOR_KEYFRAME
        if (unit.isIdr) current.firstPicture.await(FIRST_PICTURE_MILLISECONDS, TimeUnit.MILLISECONDS)
        if (current.firstPicture.count > 0) return VideoFrameSink.Outcome.WAITING_FOR_KEYFRAME
        synchronized(gate) { if (decoder === current) failures = 0 }
        return VideoFrameSink.Outcome.SHOWN
    }

    /** The running codec, or a new one when [unit] can start it. Caller holds the lock. */
    private fun usable(unit: AccessUnit): Decoder? {
        if (decoder?.hasFailed == true) failed()
        decoder?.let { return it }
        val target = surface; val stream = size; val sps = unit.sps.firstOrNull(); val pps = unit.pps.firstOrNull()
        if (target == null || stream == null || !unit.isIdr || sps == null || pps == null || !target.isValid) return null
        try {
            decoder = open(format(stream.first, stream.second, sps, pps), target)
        } catch (_: IOException) {
            failed()
        } catch (_: IllegalStateException) { // Also MediaCodec.CodecException.
            failed()
        } catch (_: IllegalArgumentException) {
            failed()
        }
        return decoder
    }

    private fun open(format: MediaFormat, target: Surface): Decoder {
        val thread = callbacks ?: HandlerThread("knot-decoder").also { it.start(); callbacks = it }
        val codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        try {
            val next = Decoder(codec)
            codec.setCallback(next, Handler(thread.looper))
            codec.configure(format, target, null, 0)
            codec.start()
            return next
        } catch (error: RuntimeException) {
            codec.release()
            throw error
        }
    }

    private fun queue(target: Decoder, index: Int, unit: AccessUnit): Boolean = try {
        val buffer = target.codec.getInputBuffer(index)
        if (buffer == null || buffer.capacity() < unit.length) false else {
            buffer.clear()
            buffer.put(unit.buffer, unit.offset, unit.length)
            lastTimestamp = maxOf(lastTimestamp + 1, System.nanoTime() / 1000)
            target.codec.queueInputBuffer(index, 0, unit.length, lastTimestamp, if (unit.isIdr) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0)
            true
        }
    } catch (_: IllegalStateException) {
        false
    }

    /** Starts over at the next keyframe, unless this device keeps failing to show anything at all. */
    private fun failed() {
        drop()
        if (++failures >= MAXIMUM_FAILURES) throw NativeException(NativeFailure.DECODER)
    }

    private fun drop() {
        val old = decoder ?: return
        decoder = null
        old.release()
    }

    companion object {
        private const val NO_BUFFER = -1
        private const val INPUT_MILLISECONDS = 500L
        private const val FIRST_PICTURE_MILLISECONDS = 500L
        private const val MAXIMUM_FAILURES = 3
        private val START_CODE = byteArrayOf(0, 0, 0, 1)

        private fun format(width: Int, height: Int, sps: ByteArray, pps: ByteArray): MediaFormat =
            MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
                setByteBuffer("csd-0", ByteBuffer.wrap(START_CODE + sps))
                setByteBuffer("csd-1", ByteBuffer.wrap(START_CODE + pps))
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, maxOf(1 shl 20, width * height * 3 / 2)) // No picture is larger than it is raw.
                setInteger(MediaFormat.KEY_PRIORITY, 0) // Real time.
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
    }
}
