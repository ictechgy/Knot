// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.nio.ByteBuffer
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows

// Authored bytes and a hand-moved clock. Nothing here opens a socket or reads a file.
private const val START = "\u0000\u0000\u0000\u0001"
private fun bytes(vararg parts: Any): ByteArray = parts.fold(ByteArray(0)) { all, part ->
    all + when (part) {
        is String -> part.toByteArray(Charsets.ISO_8859_1)
        is Int -> byteArrayOf(part.toByte())
        else -> part as ByteArray
    }
}
private fun failure(body: () -> Unit): NativeFailure = assertThrows<NativeException> { body() }.failure
private fun json(text: String, vararg keys: String) = StrictJson.parse(text.toByteArray(), keys.toSet(), 4096)
private fun video(sequence: Long, flags: Int, unit: ByteArray) =
    Packet(PacketKind.VIDEO, ByteBuffer.allocate(17 + unit.size).putLong(sequence).putLong(sequence * 16_000).put(flags.toByte()).put(unit).array())
private val idr = bytes(START, 0x67, 1, 2, START, 0x68, 3, START, 0x65, 9, 9)
private val delta = bytes(START, 0x41, 7, 7)

private fun actions(packets: List<Packet>) = packets.map { packet ->
    assertEquals(PacketKind.POINTER, packet.kind)
    PointerAction.entries.first { it.code == packet.payload[0].toInt() }
}
private fun position(packet: Packet) = ByteBuffer.wrap(packet.payload).let {
    HostPoint(it.getShort(1).toInt() and 0xffff, it.getShort(3).toInt() and 0xffff)
}
private fun wheel(packet: Packet?) = ByteBuffer.wrap(packet!!.payload).let { listOf(it.getInt(0), it.getInt(4)) }
private fun screen() = ViewportRect.of(1000.0, 500.0, 1920.0, 960.0)!!
private fun frame(fingers: Int, x: Int, y: Int, at: Long) = TouchFrame(fingers, x.toDouble(), y.toDouble(), at)

class WireProtocolTests {
    // Strict JSON

    @Test fun `strict JSON reads strings, integers and booleans`() {
        val value = json(""" { "a" : "\u00e9\n\"", "b":-12,"c" : true } """, "a", "b", "c")
        assertEquals("é\n\"", value.string("a")); assertEquals(-12L, value.integer("b")); assertTrue(value.boolean("c"))
        assertEquals(NativeFailure.MALFORMED, failure { value.string("b") })
        assertEquals(NativeFailure.MALFORMED, failure { value.integer("b", 0..5) })
        assertEquals("""{"a":"\u000a\"","b":1}""", String(StrictJson.encode(mapOf("b" to 1, "a" to "\n\""))))
    }

    @Test fun `strict JSON refuses everything ambiguous`() {
        val bad = listOf(
            "", "{}", "[]", """{"a":1}{""", """{"a":1,}""", """{"a":1,"a":1}""", """{"a":1,"\u0061":1}""", """{"b":1}""", """{"a":1,"b":1}""",
            """{"a":1.0}""", """{"a":1e2}""", """{"a":01}""", """{"a":-}""", """{"a":+1}""", """{"a":null}""", """{"a":{}}""", """{"a":[1]}""",
            """{"a":9223372036854775808}""", """{"a":truee}""", """{"a":"\x"}""", """{"a":"\u00g0"}""", """{"a":"\ud800"}""", "{\"a\":\"\n\"}", """{"a":"b""",
        )
        for (text in bad) assertEquals(NativeFailure.MALFORMED, failure { json(text, "a") }, text)
        assertThrows<NativeException> { StrictJson.parse(bytes("{\"a\":\"", 0xff, "\"}"), setOf("a"), 99) }
        assertThrows<NativeException> { StrictJson.parse("""{"a":1}""".toByteArray(), setOf("a"), 6) }
    }

    // Packets and the way in

    @Test fun `packets carry a big-endian length`() {
        assertArrayEquals(byteArrayOf(0x21, 0, 0, 0, 2, 0x68, 0x69), InputEncoder.text("hi").encoded())
        assertArrayEquals(byteArrayOf(0x24, 0, 0, 0, 0), InputEncoder.releaseAll.encoded())
        assertArrayEquals(byteArrayOf(0x25, 0, 0, 0, 0), InputEncoder.heartbeat.encoded())
        assertEquals(1000, Packet.serverHeader(bytes(3, 0, 0, 3, 0xe8)).size)
        for (bad in listOf(bytes(3, 0, 0, 0, 17), bytes(3, 0, 0x40, 0, 1), bytes(3, 0xff, 0xff, 0xff, 0xff), bytes(2, 0, 0, 0x10, 1), bytes(4, 0, 0, 0, 1),
            bytes(0x7f, 0, 0, 0, 0), bytes(0x20, 0, 0, 0, 4), bytes(0x55, 0, 0, 0, 1), bytes(2, 0, 0, 1))) assertThrows<NativeException> { Packet.serverHeader(bad) }
    }

    @Test fun `an invitation is private, pinned and spelled one way`() {
        val invitation = Invitation.parse(invitationText())
        assertEquals("192.168.0.20", invitation.address); assertEquals(48631, invitation.port)
        assertEquals("ABAB ABAB ABAB ABAB", invitation.fingerprint)
        assertFalse(invitation.token in invitation.toString())
        val bad = listOf(
            invitationText(address = "8.8.8.8"), invitationText(address = "192.168.000.20"), invitationText(address = "pc.local"), invitationText(port = 0),
            invitationText(port = 65536), invitationText(pin = "AB".repeat(32)), invitationText(pin = "ab".repeat(31)), invitationText(token = "short"),
            invitationText(token = token(5).dropLast(1) + "B"), invitationText() + "=", invitationText().replace(":v1:", ":v2:"), "knot-native:v1:", "",
        )
        for (text in bad) assertThrows<NativeException>(text) { Invitation.parse(text) }
        assertEquals(NativeFailure.UNSUPPORTED, failure { Invitation.parse(invitationText(version = 2)) })
        for (address in listOf("10.0.0.1", "172.16.0.1", "172.31.255.1", "192.168.1.1", "100.64.0.1", "100.127.0.1")) assertTrue(Invitation.isPrivateIpv4(address), address)
        for (address in listOf("172.32.0.1", "100.128.0.1", "127.0.0.1", "169.254.1.1", "10.0.0", "10.0.0.256", "10.0.0.1 ", "")) assertFalse(Invitation.isPrivateIpv4(address), address)
    }

    @Test fun `hello offers only what the viewer opted into`() {
        val invitation = Invitation.parse(invitationText())
        val plain = invitation.hello("내 폰")
        assertEquals(PacketKind.HELLO, plain.kind)
        assertEquals("내 폰", StrictJson.parse(plain.payload, setOf("v", "token", "name", "filesVersion"), 4096).string("name"))
        val full = StrictJson.parse(invitation.hello("Phone", 1, 1).payload,
            setOf("v", "token", "name", "filesVersion", "videoControlVersion", "capabilitiesVersion"), 4096)
        assertEquals(1L, full.integer("videoControlVersion")); assertEquals(1L, full.integer("capabilitiesVersion")); assertEquals(invitation.token, full.string("token"))
        assertEquals(NativeFailure.UNSUPPORTED, failure { invitation.hello("Phone", capabilitiesVersion = 2) })
        for (name in listOf("", "a\u0000", "a\u202e", "가".repeat(22))) assertEquals(NativeFailure.MALFORMED, failure { invitation.hello(name) })
    }

    @Test fun `ready names the host OS only as a whole group`() {
        assertEquals(1, HostCapabilities.WIRE_VERSION)
        val old = Ready.parse(readyJson())
        assertNull(old.capabilities); assertEquals(0, old.capabilitiesVersion); assertEquals(0, old.videoControlVersion)
        assertEquals(VideoConfiguration(1920, 1080, 60, 18_000_000), old.video)
        val mac = Ready.parse(readyJson(macCapabilities))
        assertEquals(HostCapabilities(1, HostOs.MACOS, listOf(HostVideoCodec.H264), listOf(HostPointerMode.ABSOLUTE)), mac.capabilities)
        assertEquals(1, Ready.parse(readyJson(""","qualityVersion":1,"videoControlVersion":1,"trustedVersion":1""")).videoControlVersion)
        val bad = listOf(
            ""","capabilitiesVersion":1""", macCapabilities.replace("macos", "beos"), macCapabilities.replace("h264", "h264,h264"), macCapabilities.replace("h264", ""),
            macCapabilities.replace("absolute", "absolute,psychic"), ""","videoControlVersion":1""", ""","filesVersion":2""", ""","surprise":1""",
        )
        for (extra in bad) assertEquals(NativeFailure.MALFORMED, failure { Ready.parse(readyJson(extra)) }, extra)
        assertEquals(NativeFailure.UNSUPPORTED, failure { Ready.parse(readyJson(macCapabilities.replace(":1,", ":2,"))) })
        for (change in listOf("1920" to "1921", "1080" to "4320", "true" to "false", "h264-annexb" to "hevc", ":60" to ":61", "18000000" to "41000000")) {
            assertThrows<NativeException>("$change") { Ready.parse(String(readyJson()).replace(change.first, change.second).toByteArray()) }
        }
    }

    // Pictures

    @Test fun `Annex-B units are found in place`() {
        val unit = AnnexBParser.parse(bytes("head", idr, 0, 0), 4)
        assertTrue(unit.isIdr); assertEquals(listOf(7, 8, 5), unit.nals.map { it.type })
        assertArrayEquals(bytes(0x67, 1, 2), unit.sps.single()); assertArrayEquals(bytes(0x68, 3), unit.pps.single())
        assertArrayEquals(bytes(0x65, 9, 9), unit.bytes(unit.nals[2])) // Without the trailing zeros.
        assertFalse(AnnexBParser.parse(bytes(0, 0, 1, 0x41, 7)).isIdr)
        for (bad in listOf(ByteArray(0), bytes(0x65, 1), bytes(START), bytes(START, START, 0x65, 1), bytes(START, 0xe5, 1), bytes(START, 0x78, 1),
            bytes(START, 0x67, 1), ByteArray(129 * 5) { bytes(START, 0x41)[it % 5] })) assertThrows<NativeException> { AnnexBParser.parse(bad) }
    }

    @Test fun `the receive state refuses what is out of order and stays refused`() {
        fun fresh() = ReceiveState(1, 1)
        fun ready(extra: String = macCapabilities) = Packet(PacketKind.READY, readyJson(extra))
        val good = fresh()
        assertNull(good.accept(ready()))
        assertTrue(good.accept(video(1, 1, idr))!!.accessUnit.isIdr); assertFalse(good.accept(video(5, 0, delta))!!.accessUnit.isIdr)
        assertNull(good.accept(Packet(PacketKind.HOST_HEARTBEAT))); assertEquals(5uL, good.sequence)

        val refused: Map<String, List<Packet>> = mapOf(
            "picture before ready" to listOf(video(1, 1, idr)),
            "two readies" to listOf(ready(), ready()),
            "first sequence is not one" to listOf(ready(), video(2, 1, idr)),
            "sequence repeats" to listOf(ready(), video(1, 1, idr), video(1, 1, idr)),
            "flag says keyframe" to listOf(ready(), video(1, 1, delta)),
            "flag hides keyframe" to listOf(ready(), video(1, 0, idr)),
            "unknown flag" to listOf(ready(), video(1, 2, idr)),
            "quality without its version" to listOf(ready(), Packet(PacketKind.QUALITY_STATUS, ByteArray(9))),
            "control answer without a request" to listOf(ready(""","qualityVersion":1,"videoControlVersion":1"""), Packet(PacketKind.VIDEO_CONTROL_STATUS, ByteArray(45))),
            "clipboard nobody asked for" to listOf(ready(), Packet(PacketKind.CLIPBOARD_RESPONSE, ByteArray(18))),
            "unknown error code" to listOf(Packet(PacketKind.ERROR, """{"code":"hello"}""".toByteArray())),
        )
        for ((name, packets) in refused) {
            val state = fresh()
            packets.dropLast(1).forEach { state.accept(it) }
            assertThrows<NativeException>(name) { state.accept(packets.last()) }
            assertEquals(NativeFailure.STATE, failure { state.accept(Packet(PacketKind.HOST_HEARTBEAT)) }, name) // The first refusal is final.
        }
        // A host may not use what this viewer did not offer.
        assertEquals(NativeFailure.STATE, failure { ReceiveState(1, 0).accept(ready()) })
        assertEquals("busy", ReceiveState.hostError("""{"code":"busy"}""".toByteArray()))
    }

    @Test fun `a new encoder starts exactly where the host announced it`() {
        val state = ReceiveState(1, 1)
        state.accept(Packet(PacketKind.READY, readyJson(""","qualityVersion":1,"videoControlVersion":1""")))
        state.accept(video(1, 1, idr))
        val request = VideoControlRequest(VideoControlOperation.PROFILE, 1uL, VideoConfiguration(1920, 1080, 30, 4_000_000))
        assertEquals(VideoControlRequest.BYTES, request.packet.payload.size)
        state.expect(request)
        val before = VideoConfiguration(1920, 1080, 60, 18_000_000); val after = VideoConfiguration(1280, 720, 30, 4_000_000)
        state.accept(Packet(PacketKind.VIDEO_CONTROL_STATUS, controlStatus(1, 0, 0, 0, before, 0)))
        state.accept(Packet(PacketKind.VIDEO_CONTROL_STATUS, controlStatus(1, 1, 1, 0, after, 2)))
        assertEquals(after, state.videoControl.actual)
        assertThrows<NativeException> { state.accept(video(2, 0, delta)) } // It has to be the keyframe.
    }

    // Input

    @Test fun `keys, text and pointers match the hosts' parsers`() {
        assertArrayEquals(byteArrayOf(1, 0, 0x1e, 0), InputEncoder.key(true, AndroidKeyMap.scanCode(29)!!).payload)
        assertArrayEquals(byteArrayOf(0, 0, 0x4b, 1), InputEncoder.key(false, AndroidKeyMap.scanCode(21)!!).payload)
        assertArrayEquals(bytes(5, 0xff, 0xff, 0, 1), InputEncoder.pointer(PointerAction.MIDDLE_DOWN, HostPoint(65535, 1)).payload)
        assertEquals(listOf(0x20, 0x21, 0x22, 0x23, 0x24, 0x25),
            listOf(PacketKind.KEY, PacketKind.TEXT, PacketKind.POINTER, PacketKind.WHEEL, PacketKind.RELEASE_ALL, PacketKind.HEARTBEAT).map { it.code })
        for (text in listOf("", "a\u0000b", "\ud83d", "x".repeat(513), "가".repeat(342))) assertEquals(NativeFailure.MALFORMED, failure { InputEncoder.text(text) })
        val long = "가😀".repeat(400)
        val parts = InputEncoder.textPackets(long)
        assertTrue(parts.size > 1 && parts.all { it.payload.size <= 1024 }); assertEquals(long, parts.joinToString("") { String(it.payload) })
        assertEquals(NativeFailure.MALFORMED, failure { InputEncoder.wheel(1201, 0) })
    }

    @Test fun `horizontal scrolling flips its sign for a Mac and for nothing else`() {
        assertEquals(listOf(120, -48), wheel(InputEncoder.scroll(4.0, 10.0, HostOs.WINDOWS)))
        assertEquals(listOf(120, 48), wheel(InputEncoder.scroll(4.0, 10.0, HostOs.MACOS)))
        assertEquals(listOf(120, -48), wheel(InputEncoder.scroll(4.0, 10.0, null))) // An older Windows host.
        assertEquals(listOf(1200, 0), wheel(InputEncoder.scroll(0.0, 1e9, HostOs.MACOS)))
        assertNull(InputEncoder.scroll(0.0, 0.0, null)); assertNull(InputEncoder.scroll(Double.NaN, 1.0, null))
    }

    @Test fun `every physical key has its own scan code and the device keeps its own keys`() {
        val codes = (0..400).mapNotNull { AndroidKeyMap.scanCode(it) }
        assertEquals(codes.size, codes.toSet().size); assertEquals(104, codes.size); assertTrue(codes.all { it.scan in 1..0x7f })
        for (device in listOf(3, 4, 24, 25, 26, 0, -1, 9999)) assertNull(AndroidKeyMap.scanCode(device)) // Home, Back, volume, power
        val spot = mapOf(54 to ScanCode(0x2c), 16 to ScanCode(0x0a), 62 to ScanCode(0x39), 66 to ScanCode(0x1c), 67 to ScanCode(0x0e), 112 to ScanCode(0x53, true),
            117 to ScanCode(0x5b, true), 142 to ScanCode(0x58), 144 to ScanCode(0x52), 153 to ScanCode(0x49), 158 to ScanCode(0x53), 160 to ScanCode(0x1c, true))
        for ((key, code) in spot) assertEquals(code, AndroidKeyMap.scanCode(key), "$key")
    }

    @Test fun `held keys come back up once, newest first`() {
        val keys = HeldKeys()
        assertNull(keys.press(4)); assertNull(keys.release(29))
        for (key in listOf(59, 29, 21)) keys.press(key)
        assertEquals(InputEncoder.key(true, ScanCode(0x1e)), keys.press(29)) // A repeat.
        assertEquals(listOf(ScanCode(0x4b, true), ScanCode(0x1e), ScanCode(0x2a)).map { InputEncoder.key(false, it) }, keys.releaseAll())
        assertEquals(0, keys.count); assertTrue(keys.releaseAll().isEmpty())
    }

    @Test fun `waiting input collapses motion and overflows into one release`() {
        val buffer = InputBuffer()
        for (x in 1..1000) buffer.append(InputEncoder.pointer(PointerAction.MOVE, HostPoint(x, 0)))
        buffer.append(InputEncoder.wheel(10, 0)); buffer.append(InputEncoder.wheel(20, 0)); buffer.append(InputEncoder.wheel(-5, 0))
        assertEquals(HostPoint(1000, 0), position(buffer.pop()!!)); assertEquals(listOf(30, 0), wheel(buffer.pop())); assertEquals(listOf(-5, 0), wheel(buffer.pop()))
        assertNull(buffer.pop())
        repeat(InputBuffer.MAXIMUM_PACKETS) { buffer.append(InputEncoder.text("a")) }
        assertEquals(NativeFailure.SATURATED, failure { buffer.append(InputEncoder.text("a")) })
        assertTrue(buffer.needsRecovery); assertEquals(InputEncoder.releaseAll, buffer.pop()); assertTrue(buffer.isEmpty)
        assertEquals(NativeFailure.SATURATED, failure { buffer.append(InputEncoder.text("a")) })
        buffer.recover(); buffer.append(InputEncoder.text("a"))
    }

    // Touch

    @Test fun `the viewport maps the letterboxed picture to the whole host screen`() {
        val bars = ViewportRect.of(1000.0, 1000.0, 1920.0, 1080.0)!!
        assertEquals(218.75, bars.y, 1e-9); assertEquals(562.5, bars.height, 1e-9)
        assertEquals(HostPoint(0, 0), bars.hostPoint(0.0, 218.75)); assertEquals(HostPoint(32768, 32768), bars.hostPoint(500.0, 500.0))
        assertEquals(HostPoint(0, 65535), bars.hostPoint(-1e9, 1e9)); assertNull(bars.hostPoint(Double.NaN, 0.0))
        assertTrue(bars.contains(500.0, 219.0)); assertFalse(bars.contains(500.0, 218.0))
        for (bad in listOf(0.0, -1.0, Double.NaN, Double.POSITIVE_INFINITY)) { assertNull(ViewportRect.of(bad, 1.0, 1.0, 1.0)); assertNull(ViewportRect.of(1.0, 1.0, 1.0, bad)) }
    }

    @Test fun `trackpad moves relatively, taps, and drags with one press`() {
        assertEquals(250L, MobileGesture.DOUBLE_TAP_MILLISECONDS); assertEquals(4.0, TrackpadTranslator(sensitivity = 99.0).sensitivity)
        val view = screen(); val pad = TrackpadTranslator()
        assertTrue(pad.touch(frame(1, 900, 20, 0), view).isEmpty()) // Where the finger lands does not matter.
        assertEquals(listOf(PointerAction.MOVE), actions(pad.touch(frame(1, 912, 20, 150), view)))
        assertTrue(pad.cursor.x in 33_400..33_700 && pad.cursor.y == 32768, "${pad.cursor}")
        assertTrue(pad.touch(frame(0, 912, 20, 900), view).isEmpty())

        assertTrue(pad.touch(frame(1, 0, 0, 1000), view).isEmpty())
        assertEquals(listOf(PointerAction.LEFT_DOWN), actions(pad.touch(frame(0, 0, 0, 1080), view)))
        assertEquals(1330L, pad.nextDeadline); assertTrue(pad.tick(1329).isEmpty())
        assertEquals(listOf(PointerAction.LEFT_UP), actions(pad.tick(1330)))

        val drag = listOf(frame(1, 0, 0, 2000), frame(0, 0, 0, 2080), frame(1, 0, 0, 2200), frame(1, 20, 0, 2300), frame(2, 30, 0, 2400), frame(0, 30, 0, 5000))
        assertEquals(listOf(PointerAction.LEFT_DOWN, PointerAction.MOVE, PointerAction.LEFT_UP), actions(drag.flatMap { pad.touch(it, view) }))
    }

    @Test fun `two trackpad fingers right-click or scroll the way the host expects`() {
        val view = screen(); val pad = TrackpadTranslator(HostOs.WINDOWS)
        pad.touch(frame(1, 0, 0, 0), view); pad.touch(frame(2, 20, 0, 20), view)
        assertEquals(listOf(PointerAction.RIGHT_DOWN, PointerAction.RIGHT_UP), actions(pad.touch(frame(0, 0, 0, 110), view)))
        pad.touch(frame(2, 0, 0, 1000), view); pad.touch(frame(2, 2, 2, 1010), view)
        assertEquals(listOf(120, -48), wheel(pad.touch(frame(2, 6, 12, 1020), view).single()))
        pad.hostOs = HostOs.MACOS
        assertEquals(listOf(0, 48), wheel(pad.touch(frame(2, 10, 12, 1030), view).single()))
        // The last finger of a scroll does not drag the cursor away.
        assertTrue(pad.touch(frame(1, 500, 0, 1060), view).isEmpty() && pad.touch(frame(1, 900, 0, 1070), view).isEmpty())
    }

    @Test fun `direct touch clicks, right-clicks and drags where the finger is`() {
        assertEquals(500L, MobileGesture.LONG_PRESS_MILLISECONDS)
        val view = screen(); val touch = DirectTouchTranslator()
        touch.touch(frame(1, 250, 125, 0), view)
        val click = touch.touch(frame(0, 255, 125, 90), view)
        assertEquals(listOf(PointerAction.LEFT_DOWN, PointerAction.LEFT_UP), actions(click)); assertEquals(HostPoint(16384, 16384), position(click[0]))
        touch.touch(frame(1, 262, 130, 200), view)
        assertEquals(HostPoint(16384, 16384), position(touch.touch(frame(0, 262, 130, 260), view)[0])) // A double-click stays on one pixel.

        touch.touch(frame(1, 500, 250, 1000), view)
        assertTrue(touch.tick(1499).isEmpty())
        assertEquals(listOf(PointerAction.RIGHT_DOWN, PointerAction.RIGHT_UP), actions(touch.tick(1500)))
        assertTrue(touch.touch(frame(0, 500, 250, 1600), view).isEmpty())

        touch.touch(frame(1, 250, 250, 3000), view)
        val begin = touch.touch(frame(1, 500, 250, 3040), view)
        assertEquals(listOf(PointerAction.LEFT_DOWN, PointerAction.MOVE), actions(begin)); assertEquals(16384, position(begin[0]).x)
        assertEquals(listOf(PointerAction.LEFT_UP), actions(touch.releaseAll())); assertTrue(touch.releaseAll().isEmpty())
        val bars = ViewportRect.of(1000.0, 1000.0, 1920.0, 1080.0)!!
        touch.touch(frame(0, 0, 0, 4000), view); touch.touch(frame(1, 500, 100, 5000), bars)
        assertTrue(touch.touch(frame(0, 500, 100, 5050), bars).isEmpty()) // The black bars are not the host's.
    }

    // Routes, proof and policy

    @Test fun `routes stay private, unique and at most four`() {
        assertEquals(4, EndpointRoutePlanner.MAXIMUM_ADDRESSES)
        assertEquals(listOf(48632, 48633, 48635), listOf(EnrollmentWire.ENROLLMENT_PORT, EnrollmentWire.DISCOVERY_PORT, TrustedReconnectClient.PORT))
        val six = (1..6).map { "10.0.0.$it" }
        assertEquals(six.take(4), EndpointRoutePlanner.normalize(six[0], six))
        assertEquals(listOf(six[2], six[0], six[1]), EndpointRoutePlanner.recordAuthenticated(six[2], six.take(3)))
        assertEquals(listOf("100.64.0.9", six[0], six[1]), EndpointRoutePlanner.probeCandidates(six[0], listOf("8.8.8.8", six[1], six[0]), "100.64.0.9"))
        assertEquals(NativeFailure.MALFORMED, failure { EndpointRoutePlanner.normalize(six[0], listOf("8.8.8.8")) })
    }

    @Test fun `the trusted proof is the one both hosts compute`() {
        // The frozen vector of TrustedDeviceTests.swift and the Windows checks.
        fun proof(nonce: String = "synthetic-nonce", key: Int = 7) = Invitation.encodeBase64Url(
            TrustedReconnectClient.proof("connect", "synthetic-id", nonce, "Synthetic Mac", "synthetic-pin", ByteArray(32) { key.toByte() }))
        assertEquals("5mVsd7kvPLtyBsDnCN5Kq4B1Q9wv7v3xbtcTzu8dOd8", proof())
        assertNotEquals(proof(), proof(nonce = "another")); assertNotEquals(proof(), proof(key = 8))
    }

    @Test fun `saved hosts survive a round trip and nothing unreadable is dropped`() {
        val hosts = (1..16).map { SavedHost(token(it), "PC $it", listOf("192.168.0.$it", "100.64.0.$it"), "ab".repeat(32), token(it + 50)) }
        val stored = SavedHostCodec.encode(hosts)
        assertEquals(hosts, SavedHostCodec.decode(stored)); assertTrue(SavedHostCodec.decode(ByteArray(0)).isEmpty())
        assertEquals(16, SavedHost.MAXIMUM_HOSTS); assertFalse(token(51) in hosts[0].toString())
        assertEquals(NativeFailure.OVERSIZED, failure { SavedHostCodec.encode(hosts + SavedHost(token(99), "PC", listOf("10.0.0.1"), "ab".repeat(32), token(98))) })
        val text = String(stored)
        for (bad in listOf(text.dropLast(1), text + "\n", text.replace("192.168.0.3", "8.8.8.8"), text.replace(token(2), token(1)), text.replace("\"name\"", "\"nom\""))) {
            assertThrows<NativeException> { SavedHostCodec.decode(bad.toByteArray()) }
        }
        assertEquals(listOf("100.64.0.1", "192.168.0.1"), hosts[0].reachedAt("100.64.0.1").addresses)
    }

    @Test fun `only a saved host comes back after the background`() {
        val life = LifecycleStateMachine()
        life.sessionStarted("a")
        assertNull(life.enter(ScenePhase.ACTIVE)); assertEquals(LifecycleStateMachine.Effect.RELEASE_INPUT, life.enter(ScenePhase.INACTIVE))
        assertEquals(LifecycleStateMachine.Effect.SUSPEND_AND_RELEASE_INPUT, life.enter(ScenePhase.BACKGROUND))
        assertNull(life.enter(ScenePhase.INACTIVE)); assertEquals(LifecycleStateMachine.Effect.RECONNECT_NOW, life.enter(ScenePhase.ACTIVE))
        life.sessionStarted(null); life.enter(ScenePhase.BACKGROUND)
        assertEquals(LifecycleStateMachine.Effect.RESUME_INPUT, life.enter(ScenePhase.ACTIVE))
        life.sessionStarted("a"); life.enter(ScenePhase.BACKGROUND); life.autoReconnect = false
        assertEquals(LifecycleStateMachine.Effect.RESUME_INPUT, life.enter(ScenePhase.ACTIVE)); assertNull(life.recoveryHostId)
    }

    @Test fun `deadlines are the Mac viewer's`() {
        assertEquals(10, SessionDeadlines.SILENCE_SECONDS)
        assertEquals(listOf(10_000L, 30_000L, 65_000L), listOf(SessionDeadlines.silenceMilliseconds(false, false),
            SessionDeadlines.silenceMilliseconds(false, true), SessionDeadlines.silenceMilliseconds(true, false)))
        assertEquals(listOf(1, 1, 2, 30, 30), listOf(-1, 0, 1, 5, 99).map(SessionDeadlines::reconnectDelaySeconds))
    }

    @Test fun `the profile follows the network and never exceeds what the host chose`() {
        assertEquals(NetworkClass.LAN_WIFI, NetworkClass.classify("192.168.0.2", NetworkPath()))
        assertEquals(NetworkClass.TAILSCALE_WIFI, NetworkClass.classify("100.100.1.2", NetworkPath()))
        assertEquals(NetworkClass.CELLULAR_5G, NetworkClass.classify("100.100.1.2", NetworkPath(isMetered = true)))
        assertEquals(NetworkClass.CONSTRAINED, NetworkClass.classify("10.0.0.2", NetworkPath(usesCellular = true, isConstrained = true)))
        for (network in NetworkClass.entries) assertTrue(network.recommended.isValid && network.requestedProfile.isRequestedProfile)

        val chosen = VideoConfiguration(1920, 1080, 30, 8_000_000); val adapter = BandwidthAdapter()
        assertNull(adapter.request(NetworkClass.LAN_WIFI, chosen, 0))
        val lower = adapter.request(NetworkClass.CELLULAR_5G, chosen, 1)!!
        assertEquals(1uL, lower.requestId); assertNull(adapter.request(NetworkClass.LAN_WIFI, chosen, 9000)) // Still waiting for an answer.
        adapter.accept(VideoControlStatus.parse(controlStatus(1, 1, 1, 0, lower.profile!!, 9)), 10)
        assertNull(adapter.request(NetworkClass.LAN_WIFI, lower.profile!!, 2009))
        assertEquals(chosen, adapter.request(NetworkClass.LAN_WIFI, lower.profile!!, 2010)?.profile)
    }
}
