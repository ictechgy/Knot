// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

/**
 * Turns touches, a mouse and keys into packets and remembers what is held. It shares the
 * session's lock [gate], because the session clears it and it sends through the session.
 */
class SessionInput internal constructor(private val gate: Any, private val send: (Packet) -> Boolean) {
    private val trackpad = TrackpadTranslator()
    private val direct = DirectTouchTranslator()
    private val keys = HeldKeys()
    private var button: PointerAction? = null
    private var mouse = HostPoint(32768, 32768)

    /** Changing the mode lets go of whatever the old one held. */
    var mode = TouchMode.TRACKPAD
        get() = synchronized(gate) { field }
        set(value) = synchronized(gate) { if (field != value) { releaseGestures(); field = value } }
    var sensitivity: Double
        get() = synchronized(gate) { trackpad.sensitivity }
        set(value) = synchronized(gate) { trackpad.sensitivity = value }

    /** Where the trackpad's pointer is, for hosts that do not draw it into the picture. */
    val cursor: HostPoint get() = synchronized(gate) { trackpad.cursor }

    /** When [tick] has to run even if no finger moves, on the clock of the touch frames. */
    val nextDeadline: Long?
        get() = synchronized(gate) { if (mode == TouchMode.TRACKPAD) trackpad.nextDeadline else direct.nextDeadline }

    fun tick(now: Long) = synchronized(gate) { sendAll(if (mode == TouchMode.TRACKPAD) trackpad.tick(now) else direct.tick(now)) }

    fun touch(frame: TouchFrame, viewport: ViewportRect) = synchronized(gate) {
        sendAll(if (mode == TouchMode.TRACKPAD) trackpad.touch(frame, viewport) else direct.touch(frame, viewport))
    }

    /** The system took the gesture over. What was held is released and nothing is clicked. */
    fun cancelTouch() = synchronized(gate) { releaseGestures() }

    /** False for a key that is not the host's, such as Back. */
    fun keyDown(keyCode: Int): Boolean = synchronized(gate) { keys.press(keyCode)?.let { send(it); true } ?: false }
    fun keyUp(keyCode: Int): Boolean = synchronized(gate) { keys.release(keyCode)?.let { send(it); true } ?: false }

    /** What a soft keyboard committed. Line breaks and tabs are keys to a host, not text. */
    fun text(text: String) = synchronized(gate) {
        for (line in text.replace("\r\n", "\n").split(separators)) when (line) {
            "\n" -> tap(AndroidKeyMap.ENTER)
            "\t" -> tap(AndroidKeyMap.TAB)
            else -> sendAll(InputEncoder.textPackets(line))
        }
    }
    fun backspace() = synchronized(gate) { tap(AndroidKeyMap.BACKSPACE) }

    fun mouseMove(x: Double, y: Double, viewport: ViewportRect): Unit = synchronized(gate) {
        val point = viewport.hostPoint(x, y)
        if (point == null || point == mouse) return@synchronized
        mouse = point
        send(InputEncoder.pointer(PointerAction.MOVE, point))
    }
    /** A press in the letterbox is not a click on the host. */
    fun mouseDown(action: PointerAction, x: Double, y: Double, viewport: ViewportRect): Unit = synchronized(gate) {
        if (button != null || !viewport.contains(x, y)) return@synchronized
        mouseMove(x, y, viewport)
        if (send(InputEncoder.pointer(action, mouse))) button = action
    }
    fun mouseUp() = synchronized(gate) {
        button?.let { send(InputEncoder.pointer(it.release, mouse)) }
        button = null
    }
    /** In points that the content should move by, like a two-finger scroll. */
    fun wheel(dx: Double, dy: Double) { synchronized(gate) { InputEncoder.scroll(dx, dy, trackpad.hostOs)?.let(send) } }

    /** Lets go of everything while the session goes on, for example when the window loses focus. */
    fun releaseAll() = synchronized(gate) { releaseGestures(); sendAll(keys.releaseAll()) }

    /** The host already let go of everything, so only the local record is cleared. */
    internal fun forget() = synchronized(gate) {
        trackpad.releaseAll(); direct.releaseAll(); keys.releaseAll()
        button = null
    }
    internal fun setHostOs(hostOs: HostOs?) = synchronized(gate) { trackpad.hostOs = hostOs; direct.hostOs = hostOs }

    private fun releaseGestures() {
        sendAll(trackpad.releaseAll() + direct.releaseAll())
        mouseUp()
    }
    private fun tap(keyCode: Int) {
        if (!keys.owns(keyCode)) sendAll(listOfNotNull(keys.press(keyCode), keys.release(keyCode)))
    }
    private fun sendAll(packets: List<Packet>) = packets.forEach { send(it) }

    private companion object { val separators = Regex("(?<=[\n\t])|(?=[\n\t])") }
}
