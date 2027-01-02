// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min

/** Kotlin counterpart of `MobileInputTranslator.swift`. Times are milliseconds on any steady clock. */
object MobileGesture {
    /** From a finger leaving to the next one landing: still the same tap sequence. */
    const val DOUBLE_TAP_MILLISECONDS = 250L
    const val LONG_PRESS_MILLISECONDS = 500L

    /** A finger that stays down longer than this was not a trackpad tap. */
    const val TAP_MILLISECONDS = 250L
    const val TRACKPAD_SLOP = 4.0
    const val TOUCH_SLOP = 10.0

    /** A second direct tap this close lands on the first one's spot: hosts count a double-click within a few pixels. */
    const val DOUBLE_TAP_RADIUS = 24.0
}

enum class TouchMode { TRACKPAD, DIRECT }

/** A position on the host's screen, 0...65535 on each axis. */
data class HostPoint(val x: Int, val y: Int)

/** Every finger after one event: how many, and where their centre is. Zero means the last one just left there. */
data class TouchFrame(val fingers: Int, val x: Double, val y: Double, val at: Long) {
    internal val isValid: Boolean get() = fingers >= 0 && x.isFinite() && y.isFinite()
    internal fun distanceTo(other: TouchFrame): Double = hypot(x - other.x, y - other.y)
}

/** Where the aspect-fit host picture sits inside a top-left-origin view, in density-independent points. */
class ViewportRect private constructor(val x: Double, val y: Double, val width: Double, val height: Double) {
    /** Positions in the letterbox clamp to the nearest edge of the picture. */
    fun hostPoint(px: Double, py: Double): HostPoint? {
        if (!px.isFinite() || !py.isFinite()) return null
        return HostPoint(scaled((px - x) / width), scaled((py - y) / height))
    }
    fun contains(px: Double, py: Double): Boolean = px >= x && px <= x + width && py >= y && py <= y + height
    fun viewPoint(point: HostPoint): Pair<Double, Double> = Pair(x + point.x / 65535.0 * width, y + point.y / 65535.0 * height)

    private fun scaled(fraction: Double): Int = Math.round(fraction.coerceIn(0.0, 1.0) * 65535).toInt()

    companion object {
        fun of(viewWidth: Double, viewHeight: Double, contentWidth: Double, contentHeight: Double): ViewportRect? {
            if (listOf(viewWidth, viewHeight, contentWidth, contentHeight).any { !it.isFinite() || it <= 0 }) return null
            val scale = min(viewWidth / contentWidth, viewHeight / contentHeight)
            val width = contentWidth * scale; val height = contentHeight * scale
            if (!width.isFinite() || !height.isFinite() || width <= 0 || height <= 0) return null
            return ViewportRect((viewWidth - width) / 2, (viewHeight - height) / 2, width, height)
        }
    }
}

private fun pointer(at: HostPoint, vararg actions: PointerAction): List<Packet> = actions.map { InputEncoder.pointer(it, at) }

/**
 * Relative pointer. A tap presses at once and releases when the double-tap window closes;
 * a finger that lands inside the window takes that same press over. So a drag is one
 * press, never the double-click that would open what it drags.
 */
class TrackpadTranslator(var hostOs: HostOs? = null, sensitivity: Double = 1.0) {
    private enum class Gesture { IDLE, TOUCHING, MOVING, DRAGGING, PAIR, SCROLLING, SPENT }

    var sensitivity: Double = bounded(sensitivity)
        set(value) { field = bounded(value) }
    private var cursorX = 32767.5
    private var cursorY = 32767.5
    private var gesture = Gesture.IDLE
    private var origin: TouchFrame? = null
    private var last: TouchFrame? = null
    private var began: Long? = null
    private var holdsLeft = false

    val cursor: HostPoint get() = HostPoint(Math.round(cursorX).toInt(), Math.round(cursorY).toInt())

    /** When [tick] has work to do even if no finger moves. */
    var nextDeadline: Long? = null
        private set

    fun tick(now: Long): List<Packet> = if (nextDeadline.let { it != null && now >= it }) releaseLeft() else emptyList()

    fun touch(frame: TouchFrame, viewport: ViewportRect): List<Packet> {
        if (!frame.isValid) return emptyList()
        val packets = tick(frame.at).toMutableList()
        if (frame.fingers == 0) {
            packets += lift(frame.at)
            gesture = Gesture.IDLE; origin = null; last = null; began = null
            return packets
        }
        val previous = last
        if (previous == null || previous.fingers != frame.fingers) {
            packets += fingersChanged(frame)
            origin = frame // The centre jumps with the count, which is not motion.
        } else {
            packets += moved(previous, frame, viewport)
        }
        last = frame
        return packets
    }

    /** Releases what this translator holds and ignores fingers that are still down. */
    fun releaseAll(): List<Packet> {
        gesture = if (last == null) Gesture.IDLE else Gesture.SPENT
        return releaseLeft()
    }

    private fun moved(previous: TouchFrame, frame: TouchFrame, viewport: ViewportRect): List<Packet> {
        val isBeyondSlop = origin.let { it != null && frame.distanceTo(it) > MobileGesture.TRACKPAD_SLOP }
        return when (gesture) {
            Gesture.TOUCHING -> if (!isBeyondSlop && isQuick(frame.at)) emptyList() else {
                gesture = if (holdsLeft) Gesture.DRAGGING else Gesture.MOVING
                moveCursor(previous, frame, viewport)
            }
            Gesture.MOVING, Gesture.DRAGGING -> moveCursor(previous, frame, viewport)
            Gesture.PAIR, Gesture.SCROLLING -> if (frame.fingers != 2 || (gesture == Gesture.PAIR && !isBeyondSlop)) emptyList() else {
                gesture = Gesture.SCROLLING
                listOfNotNull(InputEncoder.scroll(frame.x - previous.x, frame.y - previous.y, hostOs))
            }
            Gesture.IDLE, Gesture.SPENT -> emptyList()
        }
    }

    private fun isQuick(now: Long): Boolean = began.let { it != null && now - it <= MobileGesture.TAP_MILLISECONDS }

    private fun releaseLeft(): List<Packet> {
        nextDeadline = null
        if (!holdsLeft) return emptyList()
        holdsLeft = false
        return pointer(cursor, PointerAction.LEFT_UP)
    }

    private fun fingersChanged(frame: TouchFrame): List<Packet> {
        if (last == null) began = frame.at
        val fingers = frame.fingers
        when {
            gesture == Gesture.IDLE && fingers == 1 -> { gesture = Gesture.TOUCHING; nextDeadline = null; return emptyList() }
            gesture == Gesture.DRAGGING -> return emptyList() // The button belongs to the gesture until every finger left.
            fingers == 2 && (gesture == Gesture.IDLE || gesture == Gesture.TOUCHING) -> gesture = Gesture.PAIR
            fingers == 2 && gesture == Gesture.MOVING -> gesture = Gesture.SCROLLING
            (fingers == 1 && gesture == Gesture.PAIR) || (fingers in 1..2 && gesture == Gesture.SCROLLING) -> return emptyList()
            else -> gesture = Gesture.SPENT
        }
        return releaseLeft()
    }

    private fun lift(now: Long): List<Packet> = when (gesture) {
        Gesture.TOUCHING -> if (!isQuick(now)) releaseLeft() else {
            val packets = releaseLeft() + pointer(cursor, PointerAction.LEFT_DOWN)
            holdsLeft = true; nextDeadline = now + MobileGesture.DOUBLE_TAP_MILLISECONDS
            packets
        }
        Gesture.DRAGGING -> releaseLeft()
        Gesture.PAIR -> if (isQuick(now)) pointer(cursor, PointerAction.RIGHT_DOWN, PointerAction.RIGHT_UP) else emptyList()
        else -> emptyList()
    }

    private fun moveCursor(old: TouchFrame, new: TouchFrame, viewport: ViewportRect): List<Packet> {
        val seconds = max(0.001, (new.at - old.at) / 1000.0); val before = cursor
        val gain = sensitivity * acceleration(new.distanceTo(old) / seconds) * 65535
        cursorX = (cursorX + (new.x - old.x) * gain / viewport.width).coerceIn(0.0, 65535.0)
        cursorY = (cursorY + (new.y - old.y) * gain / viewport.height).coerceIn(0.0, 65535.0)
        return if (cursor == before) emptyList() else pointer(cursor, PointerAction.MOVE)
    }

    companion object {
        const val MAXIMUM_SENSITIVITY = 4.0
        const val MINIMUM_SENSITIVITY = 0.25

        private fun bounded(value: Double) = if (value.isFinite()) value.coerceIn(MINIMUM_SENSITIVITY, MAXIMUM_SENSITIVITY) else 1.0

        /** Slow motion stays one to one for precision; a flick covers up to three times. */
        fun acceleration(pointsPerSecond: Double): Double =
            if (pointsPerSecond.isFinite()) 1 + 2 * ((pointsPerSecond - 150) / 1350).coerceIn(0.0, 1.0) else 1.0
    }
}

/** Absolute pointer: a finger acts exactly where it touches the picture. */
class DirectTouchTranslator(var hostOs: HostOs? = null) {
    private enum class Gesture { IDLE, TOUCHING, DRAGGING, PAIR, SCROLLING, SPENT }
    private class Tap(val frame: TouchFrame, val point: HostPoint)

    private var gesture = Gesture.IDLE
    private var origin: TouchFrame? = null
    private var last: TouchFrame? = null
    private var target = HostPoint(0, 0)
    private var lastTap: Tap? = null

    val nextDeadline: Long?
        get() = if (gesture == Gesture.TOUCHING) origin?.let { it.at + MobileGesture.LONG_PRESS_MILLISECONDS } else null

    /** A finger that rested long enough right-clicks without having to lift. */
    fun tick(now: Long): List<Packet> {
        val deadline = nextDeadline
        if (deadline == null || now < deadline) return emptyList()
        gesture = Gesture.SPENT; lastTap = null
        return pointer(target, PointerAction.RIGHT_DOWN, PointerAction.RIGHT_UP)
    }

    fun touch(frame: TouchFrame, viewport: ViewportRect): List<Packet> {
        if (!frame.isValid) return emptyList()
        val point = viewport.hostPoint(frame.x, frame.y) ?: return emptyList()
        val packets = tick(frame.at).toMutableList()
        if (frame.fingers == 0) {
            packets += lift(point, frame.at)
            gesture = Gesture.IDLE; origin = null; last = null
            return packets
        }
        val previous = last
        if (previous == null || previous.fingers != frame.fingers) {
            packets += fingersChanged(frame, point, viewport.contains(frame.x, frame.y))
            origin = frame
        } else {
            packets += moved(previous, frame, point)
        }
        last = frame
        return packets
    }

    fun releaseAll(): List<Packet> {
        val packets = heldDrag()
        gesture = if (last == null) Gesture.IDLE else Gesture.SPENT
        lastTap = null
        return packets
    }

    private fun heldDrag() = if (gesture == Gesture.DRAGGING) pointer(target, PointerAction.LEFT_UP) else emptyList()

    private fun moved(previous: TouchFrame, frame: TouchFrame, point: HostPoint): List<Packet> {
        val isBeyondSlop = origin.let { it != null && frame.distanceTo(it) > MobileGesture.TOUCH_SLOP }
        val from = target
        return when (gesture) {
            Gesture.TOUCHING -> if (!isBeyondSlop) emptyList() else {
                gesture = Gesture.DRAGGING; lastTap = null; target = point
                pointer(from, PointerAction.LEFT_DOWN) + pointer(point, PointerAction.MOVE)
            }
            Gesture.DRAGGING -> if (point == from) emptyList() else {
                target = point
                pointer(point, PointerAction.MOVE)
            }
            Gesture.PAIR, Gesture.SCROLLING -> if (gesture == Gesture.PAIR && !isBeyondSlop) emptyList() else {
                // Hosts scroll whatever is under the pointer, so bring it along first.
                val bring = if (gesture == Gesture.PAIR) pointer(from, PointerAction.MOVE) else emptyList()
                gesture = Gesture.SCROLLING
                bring + listOfNotNull(InputEncoder.scroll(frame.x - previous.x, frame.y - previous.y, hostOs))
            }
            Gesture.IDLE, Gesture.SPENT -> emptyList()
        }
    }

    private fun fingersChanged(frame: TouchFrame, point: HostPoint, isInside: Boolean): List<Packet> {
        val held = heldDrag()
        when {
            isInside && frame.fingers == 1 && gesture == Gesture.IDLE -> {
                gesture = Gesture.TOUCHING
                val tap = lastTap
                val isSecond = tap != null && frame.at - tap.frame.at <= MobileGesture.DOUBLE_TAP_MILLISECONDS &&
                    frame.distanceTo(tap.frame) <= MobileGesture.DOUBLE_TAP_RADIUS
                target = if (isSecond) tap!!.point else point
            }
            isInside && frame.fingers == 2 && (gesture == Gesture.IDLE || gesture == Gesture.TOUCHING) -> {
                gesture = Gesture.PAIR; target = point
            }
            else -> gesture = Gesture.SPENT
        }
        return held
    }

    private fun lift(point: HostPoint, now: Long): List<Packet> = when (gesture) {
        Gesture.TOUCHING -> {
            lastTap = origin?.let { Tap(TouchFrame(0, it.x, it.y, now), target) }
            pointer(target, PointerAction.LEFT_DOWN, PointerAction.LEFT_UP)
        }
        Gesture.DRAGGING -> pointer(point, PointerAction.LEFT_UP)
        else -> emptyList()
    }
}
