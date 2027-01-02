// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.nio.file.Path
import java.util.concurrent.CopyOnWriteArrayList
import org.junit.jupiter.api.AfterEach
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import org.junit.jupiter.api.io.TempDir

private class MemoryStore(var hosts: List<SavedHost> = emptyList()) : HostStore {
    @Volatile var isBroken = false
    @Synchronized override fun load(): List<SavedHost> { if (isBroken) fail(NativeFailure.MALFORMED); return hosts }
    @Synchronized override fun save(hosts: List<SavedHost>) { if (isBroken) fail(NativeFailure.MALFORMED); this.hosts = hosts }
}

/** Stands where MediaCodec stands, and waits for a keyframe the same way. */
private class RecordingSink : VideoFrameSink {
    val events = CopyOnWriteArrayList<String>()
    val units = CopyOnWriteArrayList<ByteArray>()
    private var waits = true
    private var isPrepared = false
    @Synchronized override fun prepare(width: Int, height: Int) { events += "prepare $width x $height"; isPrepared = true; waits = true }
    @Synchronized override fun show(unit: AccessUnit): VideoFrameSink.Outcome {
        if (!isPrepared || (waits && !unit.isIdr)) return VideoFrameSink.Outcome.WAITING_FOR_KEYFRAME
        waits = false
        units += unit.buffer.copyOfRange(unit.offset, unit.offset + unit.length); events += if (unit.isIdr) "keyframe" else "delta"
        return VideoFrameSink.Outcome.SHOWN
    }
    @Synchronized override fun suspend() { if (isPrepared) events += "suspend"; isPrepared = false }
}

/** The whole viewer against a host on real loopback sockets. No Knot port, no device and no saved data is touched. */
class AndroidLoopbackE2ETests {
    @TempDir lateinit var folder: Path
    private val dialer = LoopbackDialer()
    private val store = MemoryStore()
    private val sink = RecordingSink()
    private val pairings = CopyOnWriteArrayList<FakePairing>()
    private val hosts = ArrayList<LoopbackHost>()
    private val phases = CopyOnWriteArrayList<ViewerPhase>()
    private val session by lazy {
        val factory = PairingSession.Factory { password, _ -> FakePairing(password).also(pairings::add) }
        AndroidViewerSession("Phone", ViewerEnvironment(store, sink, factory, dialer, reconnectDelayMilliseconds = { 40 })).apply {
            onChange = { if (phases.lastOrNull() != it.phase) phases += it.phase }
        }
    }
    private val view = ViewportRect.of(960.0, 540.0, 1920.0, 1080.0)!!

    @AfterEach fun close() { session.disconnect(); hosts.forEach { it.close() } }

    private fun host(name: String = "host", address: String = LoopbackDialer.ADDRESS) =
        LoopbackHost(TestIdentity(folder, name), dialer, address).also(hosts::add)
    private fun awaitPhase(phase: ViewerPhase) = await("$phase, was ${session.snapshot}") { session.snapshot.phase == phase }
    private fun connectSaved(saved: SavedHost) { store.hosts = listOf(saved); session.loadSavedHosts(); session.connectSaved(saved.id) }
    private fun touch(fingers: Int, x: Int, y: Int, at: Long) = session.input.touch(TouchFrame(fingers, x.toDouble(), y.toDouble(), at), view)

    @Test fun `building a session touches nothing`() {
        assertEquals(ViewerSnapshot(), session.snapshot)
        assertFalse(session.acceptsInput); assertFalse(session.input.keyUp(29))
        session.input.keyDown(29); touch(1, 5, 5, 0)
        assertTrue(dialer.dialed.isEmpty() && sink.events.isEmpty() && pairings.isEmpty())
    }

    @Test fun `a saved host streams, takes input, is released in the background and comes back by itself`() {
        val host = host(); val saved = host.saved()
        connectSaved(saved)
        awaitPhase(ViewerPhase.STREAMING)
        val viewer = host.viewers.single()
        assertEquals(1L, viewer.hello.integer("capabilitiesVersion")); assertEquals("Phone", viewer.hello.string("name"))
        await("both pictures") { sink.units.size == 2 }
        assertEquals(listOf("prepare 1920 x 1080", "keyframe", "delta"), sink.events)
        assertArrayEquals(LoopbackHost.KEYFRAME, sink.units[0]); assertArrayEquals(LoopbackHost.DELTA, sink.units[1])
        assertEquals(HostOs.MACOS, session.snapshot.hostOs); assertEquals(listOf(LoopbackDialer.ADDRESS to 48635, LoopbackDialer.ADDRESS to 48631), dialer.dialed)

        // A trackpad right-click, a Mac-signed scroll, a direct click and a key that stays down.
        touch(2, 100, 100, 0); touch(0, 100, 100, 50)
        touch(2, 100, 100, 1000); touch(2, 110, 100, 1010); touch(0, 110, 100, 1400)
        session.input.mode = TouchMode.DIRECT
        touch(1, 480, 270, 2000); touch(0, 480, 270, 2050)
        assertTrue(session.input.keyDown(29))
        val centre = HostPoint(32768, 32768)
        val expected = listOf(InputEncoder.pointer(PointerAction.RIGHT_DOWN, centre), InputEncoder.pointer(PointerAction.RIGHT_UP, centre), InputEncoder.wheel(0, 120),
            InputEncoder.pointer(PointerAction.LEFT_DOWN, centre), InputEncoder.pointer(PointerAction.LEFT_UP, centre), InputEncoder.key(true, ScanCode(0x1e)))
        await("the input, got ${viewer.input}") { viewer.input.size >= expected.size }
        assertEquals(expected, viewer.input)

        session.enter(ScenePhase.INACTIVE); session.enter(ScenePhase.BACKGROUND)
        awaitPhase(ViewerPhase.RECONNECTING)
        await("the viewer to leave") { viewer.isGone }
        assertEquals(PacketKind.RELEASE_ALL, viewer.received.last().kind)
        assertEquals("suspend", sink.events.last()); assertFalse(session.acceptsInput)
        assertEquals(2, dialer.dialed.size) // Nothing is dialed while the app is away.

        session.enter(ScenePhase.ACTIVE)
        awaitPhase(ViewerPhase.STREAMING)
        assertEquals(2, host.viewers.size); assertEquals(listOf("connect", "connect"), host.trustedOperations)
        assertTrue(host.viewers[1].input.isEmpty()) // The key that was down does not come along.
        session.disconnect()
        awaitPhase(ViewerPhase.IDLE)
        assertNull(session.snapshot.end)
    }

    @Test fun `an unreachable address falls back once and the one that worked is remembered`() {
        val host = host(address = "100.64.0.7")
        dialer.unreachable("192.168.0.20", 48635)
        val saved = host.saved(listOf("192.168.0.20", "100.64.0.7"))
        connectSaved(saved)
        awaitPhase(ViewerPhase.STREAMING)
        assertEquals(listOf("192.168.0.20" to 48635, "100.64.0.7" to 48635, "100.64.0.7" to 48631), dialer.dialed)
        assertEquals(listOf("100.64.0.7", "192.168.0.20"), store.hosts.single().addresses)
        assertEquals(store.hosts, session.snapshot.savedHosts)
        session.enter(ScenePhase.BACKGROUND); dialer.dialed.clear()
        session.enter(ScenePhase.ACTIVE)
        awaitPhase(ViewerPhase.STREAMING)
        assertEquals("100.64.0.7" to 48635, dialer.dialed.first())
    }

    @Test fun `another certificate ends it before anything is sent and no other address is tried`() {
        val impostor = host("impostor"); val real = host("real", "100.64.0.7")
        connectSaved(real.saved(listOf(LoopbackDialer.ADDRESS, "100.64.0.7")))
        awaitPhase(ViewerPhase.FAILED)
        assertEquals(SessionEnd.Native(NativeFailure.CERTIFICATE_PIN_MISMATCH), session.snapshot.end)
        await("the refused handshake") { impostor.refusedHandshakes.size == 1 }
        assertTrue(impostor.trustedOperations.isEmpty() && impostor.viewers.isEmpty() && real.trustedOperations.isEmpty())
        Thread.sleep(150) // Longer than the delay before a retry.
        assertEquals(listOf(LoopbackDialer.ADDRESS to 48635), dialer.dialed)
    }

    @Test fun `the media port is pinned on its own before hello`() {
        val impostor = host("impostor")
        val invitation = Invitation.parse(invitationText(pin = TestIdentity(folder, "real").pin))
        assertThrows<CertificatePinMismatchException> { PinnedTlsChannel(invitation, dialer).start() }
        session.connect(invitation)
        awaitPhase(ViewerPhase.FAILED)
        assertEquals(SessionEnd.Native(NativeFailure.CERTIFICATE_PIN_MISMATCH), session.snapshot.end)
        await("both refused handshakes") { impostor.refusedHandshakes.size == 2 }
        assertTrue(impostor.viewers.isEmpty())
    }

    @Test fun `a matching pin does not excuse a wrong purpose, name or date`() {
        val good = TestIdentity(folder, "good")
        assertNull(CertificatePin.refusal(good.certificate, good.pin))
        assertEquals(NativeFailure.CERTIFICATE_PIN_MISMATCH, CertificatePin.refusal(good.certificate, "0".repeat(64))?.failure)
        val bad = mapOf(
            "purpose" to TestIdentity(folder, "purpose", "EKU=clientAuth", "SAN=dns:knot-native"), "no purpose" to TestIdentity(folder, "none", "SAN=dns:knot-native"),
            "name" to TestIdentity(folder, "name", "EKU=serverAuth", "SAN=dns:example"), "no name" to TestIdentity(folder, "bare", "EKU=serverAuth"),
            "expired" to TestIdentity(folder, "old", validFrom = "-9d"), "not yet" to TestIdentity(folder, "early", validFrom = "+2d"),
        )
        for ((name, identity) in bad) assertEquals(NativeFailure.CERTIFICATE_POLICY, CertificatePin.refusal(identity.certificate, identity.pin)?.failure, name)
    }

    @Test fun `a locked host is asked again until it is unlocked`() {
        val host = host(); host.isLocked = true
        connectSaved(host.saved())
        await("two busy answers") { host.trustedOperations.size >= 2 }
        assertTrue(session.snapshot.phase in setOf(ViewerPhase.RECONNECTING, ViewerPhase.CONNECTING)); assertNull(session.snapshot.end)
        assertTrue(host.viewers.isEmpty())
        host.isLocked = false
        awaitPhase(ViewerPhase.STREAMING)
        assertTrue(ViewerPhase.RECONNECTING in phases)
    }

    @Test fun `a lost connection is reopened through the trusted port`() {
        val host = host()
        connectSaved(host.saved())
        awaitPhase(ViewerPhase.STREAMING)
        host.viewers[0].socket.close()
        await("the second connection") { host.viewers.size == 2 }
        awaitPhase(ViewerPhase.STREAMING)
    }

    @Test fun `a host that forgot this device is not asked twice`() {
        val host = host(); val saved = host.saved()
        connectSaved(saved)
        awaitPhase(ViewerPhase.STREAMING)
        TrustedReconnectClient(saved, "Phone", dialer = dialer).revoke()
        assertTrue(host.devices.isEmpty())
        session.enter(ScenePhase.BACKGROUND); session.enter(ScenePhase.ACTIVE)
        awaitPhase(ViewerPhase.FAILED)
        assertEquals(SessionEnd.Native(NativeFailure.TRUST), session.snapshot.end)
        Thread.sleep(150)
        assertEquals(listOf("connect", "revoke", "connect"), host.trustedOperations); assertEquals(1, host.viewers.size)
        assertEquals(1, store.hosts.size) // Only the person removes it.
    }

    @Test fun `removing a saved host also asks the host to forget this device`() {
        val host = host(); val saved = host.saved()
        store.hosts = listOf(saved); session.loadSavedHosts()
        session.forget(saved.id)
        assertTrue(store.hosts.isEmpty() && session.snapshot.savedHosts.isEmpty())
        await("the revocation") { host.devices.isEmpty() }
    }

    @Test fun `a number leads to a picture, a saved host and a way back`() {
        val host = host(); host.showNumber("12345678")
        session.connect(PairingRequest(LoopbackDialer.ADDRESS, "12345678", remembers = true))
        await("the registration, was ${session.snapshot}") { session.snapshot.notice == SessionNotice.REGISTERED }
        assertEquals(ViewerPhase.STREAMING, session.snapshot.phase)
        val saved = store.hosts.single()
        assertEquals("Nearby Mac", saved.name); assertEquals(listOf(LoopbackDialer.ADDRESS), saved.addresses); assertTrue(saved.id in host.devices)
        assertTrue(pairings.single().isClosed)
        assertEquals(listOf(ViewerPhase.CHECKING_NUMBER, ViewerPhase.CONNECTING, ViewerPhase.APPROVAL, ViewerPhase.PREPARING, ViewerPhase.STREAMING), phases)
        session.enter(ScenePhase.BACKGROUND); session.enter(ScenePhase.ACTIVE)
        await("the way back") { host.viewers.size == 2 }
        awaitPhase(ViewerPhase.STREAMING)
    }

    @Test fun `a wrong number ends the attempt without a media connection`() {
        val host = host(); host.showNumber("12345678")
        session.connect(PairingRequest(LoopbackDialer.ADDRESS, "87654321", remembers = true))
        awaitPhase(ViewerPhase.FAILED)
        assertEquals(SessionEnd.Enrollment(EnrollmentFailure.AUTHENTICATION), session.snapshot.end)
        assertTrue(host.viewers.isEmpty() && store.hosts.isEmpty() && pairings.single().isClosed)
    }

    @Test fun `an unreadable list registers nothing and keeps the picture`() {
        val host = host(); host.showNumber("12345678"); store.isBroken = true
        session.connect(PairingRequest(LoopbackDialer.ADDRESS, "12345678", remembers = true))
        await("the notice") { session.snapshot.notice == SessionNotice.REGISTRATION_UNREADABLE }
        assertEquals(ViewerPhase.STREAMING, session.snapshot.phase); assertTrue(host.trustedOperations.isEmpty() && host.devices.isEmpty())
    }

    @Test fun `an invitation works once and does not come back from the background`() {
        val host = host()
        session.connect(Invitation.parse(host.invitation()))
        awaitPhase(ViewerPhase.STREAMING)
        session.enter(ScenePhase.BACKGROUND)
        assertEquals(SessionEnd.Local.LEFT_APP, session.snapshot.end)
        session.enter(ScenePhase.ACTIVE)
        assertEquals(ViewerPhase.FAILED, session.snapshot.phase); assertEquals(1, host.viewers.size)
    }

    @Test fun `a host that breaks the protocol ends the session`() {
        val host = host(); host.sendsPictures = false
        connectSaved(host.saved())
        awaitPhase(ViewerPhase.PREPARING)
        host.viewers.single().picture(2, true)
        awaitPhase(ViewerPhase.FAILED)
        assertEquals(SessionEnd.Native(NativeFailure.MALFORMED), session.snapshot.end); assertTrue(sink.units.isEmpty())
    }
}
