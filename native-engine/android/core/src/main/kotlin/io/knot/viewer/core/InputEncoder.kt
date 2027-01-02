// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.nio.ByteBuffer
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.sign

/** Viewer input as the hosts read it. The counterpart of `Input.swift` and `ViewerInputEncoder.cs`. */
object InputEncoder {
    const val WHEEL_LIMIT = 1200
    const val MAXIMUM_TEXT_BYTES = 1024
    const val MAXIMUM_TEXT_UNITS = 512
    private const val TICKS_PER_POINT = 12.0

    val releaseAll = Packet(PacketKind.RELEASE_ALL)
    val heartbeat = Packet(PacketKind.HEARTBEAT)

    fun key(down: Boolean, code: ScanCode): Packet {
        demand(code.scan in 1..255, NativeFailure.MALFORMED)
        return Packet(PacketKind.KEY, ByteBuffer.allocate(4).put(flag(down)).putShort(code.scan.toShort()).put(flag(code.isExtended)).array())
    }

    fun text(text: String): Packet {
        val bytes = text.toByteArray()
        demand(bytes.size in 1..MAXIMUM_TEXT_BYTES && text.length <= MAXIMUM_TEXT_UNITS && '\u0000' !in text &&
            Charsets.UTF_16BE.newEncoder().canEncode(text), NativeFailure.MALFORMED)
        return Packet(PacketKind.TEXT, bytes)
    }

    /** Splits what a keyboard committed at once, never inside a character. */
    fun textPackets(text: String): List<Packet> {
        val packets = ArrayList<Packet>()
        val part = StringBuilder()
        var bytes = 0
        for (point in text.codePoints().toArray()) {
            if (point == 0 || point in 0xd800..0xdfff) continue
            val character = String(Character.toChars(point)); val size = character.toByteArray().size
            if (bytes + size > MAXIMUM_TEXT_BYTES || part.length + character.length > MAXIMUM_TEXT_UNITS) {
                packets += text(part.toString())
                part.setLength(0); bytes = 0
            }
            part.append(character); bytes += size
        }
        if (part.isNotEmpty()) packets += text(part.toString())
        return packets
    }

    fun pointer(action: PointerAction, at: HostPoint): Packet =
        Packet(PacketKind.POINTER, ByteBuffer.allocate(5).put(action.code.toByte()).putShort(at.x.toShort()).putShort(at.y.toShort()).array())

    /** Ticks exactly as they go on the wire. */
    fun wheel(vertical: Int, horizontal: Int): Packet {
        demand(vertical in -WHEEL_LIMIT..WHEEL_LIMIT && horizontal in -WHEEL_LIMIT..WHEEL_LIMIT, NativeFailure.MALFORMED)
        return Packet(PacketKind.WHEEL, ByteBuffer.allocate(8).putInt(vertical).putInt(horizontal).array())
    }

    /**
     * Content follows the fingers. Positive vertical is up on both hosts, but positive
     * horizontal is left on macOS and right on Windows. A host that names no OS is a
     * Windows host that predates capabilities. Null when nothing would move.
     */
    fun scroll(dx: Double, dy: Double, hostOs: HostOs?): Packet? {
        if (!dx.isFinite() || !dy.isFinite()) return null
        val vertical = ticks(dy); val horizontal = ticks(if (hostOs == HostOs.MACOS) dx else -dx)
        return if (vertical == 0 && horizontal == 0) null else wheel(vertical, horizontal)
    }

    private fun ticks(points: Double): Int {
        val bound = WHEEL_LIMIT / TICKS_PER_POINT
        val exact = points.coerceIn(-bound, bound) * TICKS_PER_POINT
        return (sign(exact) * floor(abs(exact) + 0.5)).toInt() // Away from zero, like Swift.
    }

    private fun flag(value: Boolean): Byte = if (value) 1 else 0
}

enum class PointerAction(val code: Int) {
    MOVE(0), LEFT_DOWN(1), LEFT_UP(2), RIGHT_DOWN(3), RIGHT_UP(4), MIDDLE_DOWN(5), MIDDLE_UP(6);

    /** The release that belongs to a press. */
    val release: PointerAction
        get() = when (this) {
            LEFT_DOWN -> LEFT_UP
            RIGHT_DOWN -> RIGHT_UP
            MIDDLE_DOWN -> MIDDLE_UP
            else -> this
        }
}

data class ScanCode(val scan: Int, val isExtended: Boolean = false)

/**
 * Key codes of Android's `KeyEvent` to Windows set-1 scan codes, by number because this
 * module has no Android classes. Pause has no single-code form on this wire. Back, Home
 * and the volume keys are missing on purpose: they belong to the device.
 */
object AndroidKeyMap {
    const val ENTER = 66
    const val TAB = 61
    const val BACKSPACE = 67
    const val CAPS_LOCK = 115

    private val map: Map<Int, ScanCode> = buildMap {
        fun run(first: Int, vararg scans: Int, extended: Boolean = false) =
            scans.forEachIndexed { offset, scan -> put(first + offset, ScanCode(scan, extended)) }
        run(29, 0x1e, 0x30, 0x2e, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32) // A-M
        run(42, 0x31, 0x18, 0x19, 0x10, 0x13, 0x1f, 0x14, 0x16, 0x2f, 0x11, 0x2d, 0x15, 0x2c) // N-Z
        run(7, 0x0b, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a) // 0-9
        run(19, 0x48, 0x50, 0x4b, 0x4d, extended = true) // Up, Down, Left, Right
        run(55, 0x33, 0x34, 0x38) // Comma, Period, Left Alt
        run(58, 0x38, extended = true) // Right Alt
        run(59, 0x2a, 0x36, 0x0f, 0x39) // Left Shift, Right Shift, Tab, Space
        run(66, 0x1c, 0x0e, 0x29, 0x0c, 0x0d, 0x1a, 0x1b, 0x2b, 0x27, 0x28, 0x35) // Enter, Backspace, ` - = [ ] \ ; ' /
        run(82, 0x5d, extended = true) // Menu
        run(92, 0x49, 0x51, extended = true) // Page Up, Page Down
        run(111, 0x01) // Escape
        run(112, 0x53, extended = true) // Delete
        run(113, 0x1d) // Left Control
        run(114, 0x1d, extended = true) // Right Control
        run(115, 0x3a, 0x46) // Caps Lock, Scroll Lock
        run(117, 0x5b, 0x5c, extended = true) // Left Meta, Right Meta
        run(120, 0x37, extended = true) // Print Screen
        run(122, 0x47, 0x4f, 0x52, extended = true) // Home, End, Insert
        run(131, 0x3b, 0x3c, 0x3d, 0x3e, 0x3f, 0x40, 0x41, 0x42, 0x43, 0x44, 0x57, 0x58) // F1-F12
        run(143, 0x45, 0x52, 0x4f, 0x50, 0x51, 0x4b, 0x4c, 0x4d, 0x47, 0x48, 0x49) // Num Lock, keypad 0-9
        run(154, 0x35, extended = true) // Keypad /
        run(155, 0x37, 0x4a, 0x4e, 0x53) // Keypad * - + .
        run(160, 0x1c, extended = true) // Keypad Enter
        run(161, 0x59) // Keypad =
    }

    fun scanCode(keyCode: Int): ScanCode? = map[keyCode]
}

/** Remembers which keys went down, so that exactly those come back up. */
class HeldKeys {
    private val held = LinkedHashMap<Int, ScanCode>() // In press order.
    val count: Int get() = held.size
    fun owns(keyCode: Int): Boolean = keyCode in held

    /** Android repeats a held key by itself, and every repeat is another press here. */
    fun press(keyCode: Int): Packet? {
        val code = held[keyCode] ?: AndroidKeyMap.scanCode(keyCode) ?: return null
        held[keyCode] = code
        return InputEncoder.key(true, code)
    }

    /** Nothing goes out for a key that was never pressed here. */
    fun release(keyCode: Int): Packet? = held.remove(keyCode)?.let { InputEncoder.key(false, it) }

    /** One release per held key, newest first. Calling it again returns nothing. */
    fun releaseAll(): List<Packet> = held.keys.reversed().mapNotNull(::release)
}

/**
 * Input that waits for the writer. Motion collapses into the newest position, and when it
 * overflows everything unsent is dropped for one release. Not synchronized.
 */
class InputBuffer {
    private val queue = ArrayDeque<Packet>()
    private var byteCount = 0
    var needsRecovery = false
        private set
    val isEmpty: Boolean get() = queue.isEmpty()

    fun append(packet: Packet) {
        demand(packet.kind in accepted, NativeFailure.MALFORMED)
        val isControl = packet.kind == PacketKind.VIDEO_CONTROL
        demand(isControl || !needsRecovery, NativeFailure.SATURATED)
        if (isControl) demand(queue.none { it.kind == PacketKind.VIDEO_CONTROL }, NativeFailure.SATURATED)
        if (isMotion(packet) && queue.lastOrNull()?.let(::isMotion) == true) remove(queue.size - 1)
        val merged = if (packet.kind == PacketKind.WHEEL) queue.lastOrNull()?.let { mergedWheel(it, packet) } else null
        if (merged != null) remove(queue.size - 1)
        if (queue.size >= MAXIMUM_PACKETS || byteCount + packet.wireByteCount > MAXIMUM_BYTES) {
            if (!isControl) revoke()
            fail(NativeFailure.SATURATED)
        }
        add(merged ?: packet)
    }

    fun pop(): Packet? = if (queue.isEmpty()) null else remove(0)

    /** Drops what was not sent, and lets the host release what it holds. */
    fun revoke() {
        val controls = queue.filter { it.kind == PacketKind.VIDEO_CONTROL }
        queue.clear(); byteCount = 0
        add(InputEncoder.releaseAll)
        controls.forEach(::add)
        needsRecovery = true
    }

    /** Only a new touch or a return to the app admits input again. */
    fun recover() { needsRecovery = false }

    private fun add(packet: Packet) { queue += packet; byteCount += packet.wireByteCount }
    private fun remove(index: Int): Packet = queue.removeAt(index).also { byteCount -= it.wireByteCount }
    private fun isMotion(packet: Packet) = packet.kind == PacketKind.POINTER && packet.payload[0].toInt() == PointerAction.MOVE.code

    /** Null when the directions differ: a reversal can matter at the end of a page. */
    private fun mergedWheel(last: Packet, next: Packet): Packet? {
        if (last.kind != PacketKind.WHEEL) return null
        val old = ByteBuffer.wrap(last.payload); val new = ByteBuffer.wrap(next.payload)
        val sums = listOf(0, 4).map { at ->
            val a = old.getInt(at); val b = new.getInt(at)
            if (a != 0 && b != 0 && a.sign != b.sign) return null
            (a + b).takeIf { it in -InputEncoder.WHEEL_LIMIT..InputEncoder.WHEEL_LIMIT } ?: return null
        }
        return InputEncoder.wheel(sums[0], sums[1])
    }

    private val Int.sign: Int get() = compareTo(0)

    companion object {
        const val MAXIMUM_PACKETS = 256
        const val MAXIMUM_BYTES = 16_384
        private val accepted = setOf(PacketKind.KEY, PacketKind.TEXT, PacketKind.POINTER, PacketKind.WHEEL, PacketKind.VIDEO_CONTROL)
    }
}
