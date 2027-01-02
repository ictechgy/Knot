// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.io.IOException

/** Where pictures go. [show] runs on the session's reader; the others must return quickly. */
interface VideoFrameSink {
    enum class Outcome { SHOWN, WAITING_FOR_KEYFRAME }

    /** Starts a stream, or a new encoder within one. Decoding begins at the next keyframe. */
    fun prepare(width: Int, height: Int)
    /** May hold the reader for a moment, which slows the host down through TCP. Throws when it cannot decode. */
    fun show(unit: AccessUnit): Outcome
    /** The app is leaving the screen or the session ended: forget the stream. Without one, [show] does nothing. */
    fun suspend()
}

/** Everything the session reaches outside itself. Only tests change more than the first three. */
class ViewerEnvironment(
    val store: HostStore, val sink: VideoFrameSink, val pairing: PairingSession.Factory,
    val dialer: Dialer = Dialer.Direct,
    val reconnectDelayMilliseconds: (Int) -> Long = { SessionDeadlines.reconnectDelaySeconds(it) * 1000L },
    val now: () -> Long = { System.nanoTime() / 1_000_000 },
)

/**
 * One session at a time, the counterpart of `IOSViewerModel.swift` without any Android
 * class. Constructing it reads, opens and starts nothing. Every method may be called from
 * the main thread: none waits for the network.
 */
class AndroidViewerSession(private val viewerName: String, private val environment: ViewerEnvironment) {
    private sealed interface Start {
        class Saved(val host: SavedHost) : Start
        class Invited(val invitation: Invitation) : Start
        class Number(val request: PairingRequest) : Start
    }
    /** One try, from the first socket to the last. Its thread waits for the one before it to end. */
    private inner class Attempt(val start: Start, val delay: Long, var previous: Thread?) {
        val scope = CancelScope()
        var writer: SessionWriter? = null
        /** Waits for the first picture, because a host registers only a viewer it shows. */
        var unregistered: EnrolledHost? = null
        var adapter = BandwidthAdapter()
        var actual: VideoConfiguration? = null
        var hostAddress = ""
        var controlsVideo = false
        var controlBegan: Long? = null
        var resetBegan: Long? = null
        var isAwake = delay == 0L
        val thread = Thread({ execute(this) }, "knot-session").apply { isDaemon = true }
    }

    /** Guards everything below and [input]. Nothing waits for the network while holding it. */
    private val gate = Object()
    private val lifecycle = LifecycleStateMachine()
    private var attempt: Attempt? = null
    private var lastThread: Thread? = null
    private var tries = 0
    private var phaseBegan = 0L
    private var path = NetworkPath()

    init { demand(Invitation.isValidLabel(viewerName), NativeFailure.MALFORMED) }

    /** Fingers, mouse and keys. What arrives while input is not accepted is dropped. */
    val input = SessionInput(gate, ::send)

    var snapshot = ViewerSnapshot()
        get() = synchronized(gate) { field }
        private set(value) { if (field != value) { field = value; onChange?.invoke(value) } }

    /** Called in order with every change, on any thread. It must not wait or call back in. */
    var onChange: ((ViewerSnapshot) -> Unit)? = null
        set(value) = synchronized(gate) { field = value }

    var autoReconnect: Boolean
        get() = synchronized(gate) { lifecycle.autoReconnect }
        set(value) = synchronized(gate) { lifecycle.autoReconnect = value }

    val acceptsInput: Boolean
        get() = synchronized(gate) {
            val current = attempt
            snapshot.phase == ViewerPhase.STREAMING && !snapshot.isInputPaused && current != null &&
                current.adapter.pending == null && current.resetBegan == null
        }

    // What the person asks for

    /** Reads the store, so call it off the main thread. */
    fun loadSavedHosts() {
        val hosts = try { environment.store.load() } catch (_: Exception) { null }
        synchronized(gate) {
            snapshot = if (hosts != null) snapshot.copy(savedHosts = hosts) else snapshot.copy(end = SessionEnd.Local.STORE_UNREADABLE)
        }
    }
    /** One use, whatever happens next, so there is nothing to come back with. */
    fun connect(invitation: Invitation) = begin(null, Start.Invited(invitation))
    fun connect(request: PairingRequest) = begin(null, Start.Number(request))
    fun connectSaved(id: String) = synchronized(gate) {
        snapshot.savedHosts.firstOrNull { it.id == id }?.let { begin(id, Start.Saved(it)) } ?: Unit
    }
    fun disconnect() = synchronized(gate) { lifecycle.clearRecovery(); end(ViewerPhase.IDLE, null) }
    fun clearNotice() = synchronized(gate) { snapshot = snapshot.copy(notice = null) }

    /** Writes the store, so call it off the main thread. */
    fun forget(id: String) {
        val host = synchronized(gate) {
            if (lifecycle.recoveryHostId == id) disconnect()
            snapshot.savedHosts.firstOrNull { it.id == id }
        } ?: return
        val left = try { environment.store.remove(id) } catch (_: Exception) { null }
        synchronized(gate) {
            snapshot = if (left != null) snapshot.copy(savedHosts = left) else snapshot.copy(end = SessionEnd.Local.STORE_NOT_CHANGED)
        }
        // The host may be offline. Its own device list can revoke this device too.
        if (left != null) registrar().undo(host)
    }

    fun enter(phase: ScenePhase): Unit = synchronized(gate) {
        when (lifecycle.enter(phase)) {
            LifecycleStateMachine.Effect.RELEASE_INPUT -> releaseInput()
            LifecycleStateMachine.Effect.RESUME_INPUT -> recoverInput()
            LifecycleStateMachine.Effect.SUSPEND_AND_RELEASE_INPUT -> if (snapshot.phase.isBusy) {
                val returns = lifecycle.recoveryHostId != null
                end(if (returns) ViewerPhase.RECONNECTING else ViewerPhase.FAILED, if (returns) null else SessionEnd.Local.LEFT_APP)
            }
            LifecycleStateMachine.Effect.RECONNECT_NOW -> { tries = 0; reopenSavedHost(0) }
            null -> Unit
        }
    }

    /** A network that came back ends the wait for the next try. Any other change may change the picture's profile. */
    fun networkChanged(next: NetworkPath) = synchronized(gate) {
        val cameBack = !path.isUsable && next.isUsable
        path = next
        attempt?.let { if (cameBack) { it.isAwake = true; gate.notifyAll() } else adapt(it) } ?: Unit
    }

    /** Unsent input is dropped and the host releases what it holds. */
    fun releaseInput() = synchronized(gate) {
        if (!snapshot.phase.isConnected) return@synchronized
        attempt?.writer?.releaseInput()
        input.forget()
        snapshot = snapshot.copy(isInputPaused = true)
    }
    fun recoverInput() = synchronized(gate) {
        if (!snapshot.phase.isConnected) return@synchronized
        attempt?.writer?.recoverInput()
        snapshot = snapshot.copy(isInputPaused = false)
    }

    private fun send(packet: Packet): Boolean = synchronized(gate) {
        val writer = attempt?.writer
        if (writer == null || !acceptsInput) return@synchronized false
        if (writer.offer(packet)) return@synchronized true
        if (writer.needsRecovery) releaseInput()
        false
    }

    // One attempt

    private fun begin(savedHostId: String?, start: Start) = synchronized(gate) {
        if (snapshot.phase.isBusy || lifecycle.phase == ScenePhase.BACKGROUND) return@synchronized
        lifecycle.sessionStarted(savedHostId); tries = 0
        open(start, 0)
    }

    private fun open(start: Start, delay: Long) {
        teardown()
        val next = Attempt(start, delay, lastThread)
        attempt = next; lastThread = next.thread
        if (delay == 0L) show(if (start is Start.Number) ViewerPhase.CHECKING_NUMBER else ViewerPhase.CONNECTING)
        else show(ViewerPhase.RECONNECTING) { it.copy(retrySeconds = ((delay + 999) / 1000).toInt()) }
        next.thread.start()
    }

    private fun execute(current: Attempt) {
        try {
            current.previous?.join() // It owned the decoder.
            current.previous = null
            if (!waitForTurn(current)) return
            stream(current, ticket(current))
        } catch (error: IOException) {
            failed(error, current)
        } catch (_: RuntimeException) {
            failed(NativeException(NativeFailure.STATE), current)
        }
    }
    private fun waitForTurn(current: Attempt): Boolean = synchronized(gate) {
        val until = environment.now() + current.delay
        while (attempt === current && !current.isAwake) {
            val remaining = until - environment.now()
            if (remaining <= 0) break
            gate.wait(remaining)
        }
        if (attempt !== current) return@synchronized false
        if (current.delay > 0) show(ViewerPhase.CONNECTING) { it.copy(retrySeconds = null) }
        true
    }

    /** The one-use invitation that every way in ends with. */
    private fun ticket(current: Attempt): Invitation = when (val start = current.start) {
        is Start.Invited -> start.invitation
        is Start.Number -> {
            val enrolled = EnrollmentClient(environment.pairing, current.scope, environment.dialer).enroll(start.request, viewerName)
            change(current) { if (start.request.remembers) current.unregistered = enrolled; show(ViewerPhase.CONNECTING) }
            enrolled.invitation
        }
        is Start.Saved -> {
            val proven = TrustedReconnectClient(start.host, viewerName, current.scope, environment.dialer).connect()
            if (proven.host != start.host) {
                // Losing this only costs a slower probe next time.
                val hosts = try { environment.store.upsert(proven.host) } catch (_: Exception) { null }
                change(current) { if (hosts != null) snapshot = snapshot.copy(savedHosts = hosts) }
            }
            proven.invitation
        }
    }

    private fun stream(current: Attempt, invitation: Invitation) {
        val channel = current.scope.own(PinnedTlsChannel(invitation, environment.dialer))
        change(current) { current.hostAddress = invitation.address; snapshot = snapshot.copy(fingerprint = invitation.fingerprint) }
        channel.start()
        channel.send(invitation.hello(viewerName, videoControlVersion = 1, capabilitiesVersion = HostCapabilities.WIRE_VERSION))
        val state = ReceiveState(videoControlVersion = 1, capabilitiesVersion = HostCapabilities.WIRE_VERSION)
        val writer = SessionWriter(channel, state, environment.now, { tick(current) }, { failed(it, current) })
        change(current) { current.writer = writer; show(ViewerPhase.APPROVAL) }
        writer.start()
        while (true) {
            val header = Packet.serverHeader(channel.readExactly(Packet.HEADER_BYTES, silence(current)))
            val packet = Packet(header.kind, channel.readExactly(header.size, silence(current)))
            val video = state.accept(packet)
            when (packet.kind) {
                PacketKind.READY -> change(current) {
                    val ready = state.ready!!
                    current.controlsVideo = ready.videoControlVersion == 1
                    input.setHostOs(ready.capabilities?.hostOs)
                    startPicture(current, ready.video)
                    show(ViewerPhase.PREPARING) { it.copy(hostOs = ready.capabilities?.hostOs) }
                }
                PacketKind.VIDEO -> if (environment.sink.show(video!!.accessUnit) == VideoFrameSink.Outcome.SHOWN) change(current) { shown(current) }
                PacketKind.VIDEO_CONTROL_STATUS -> change(current) { answered(current, VideoControlStatus.parse(packet.payload)) }
                PacketKind.QUALITY_STATUS -> change(current) {
                    val quality = QualityStatus.parse(packet.payload)
                    current.actual = current.actual?.copy(fps = quality.fps, bitrate = quality.bitrate)
                }
                PacketKind.ERROR -> throw HostRefusalException(ReceiveState.hostError(packet.payload))
                else -> change(current) { }
            }
        }
    }

    private fun silence(current: Attempt): Long = synchronized(gate) {
        SessionDeadlines.silenceMilliseconds(snapshot.phase == ViewerPhase.APPROVAL, current.adapter.pending != null)
    }
    private fun startPicture(current: Attempt, video: VideoConfiguration) {
        environment.sink.prepare(video.width, video.height)
        current.actual = video
        snapshot = snapshot.copy(videoWidth = video.width, videoHeight = video.height)
    }
    private fun shown(current: Attempt) {
        current.resetBegan = null
        if (snapshot.phase != ViewerPhase.PREPARING) return
        tries = 0
        show(ViewerPhase.STREAMING)
        current.unregistered?.let { register(it, current) }
        current.unregistered = null
        adapt(current)
    }
    private fun answered(current: Attempt, answer: VideoControlStatus) {
        current.adapter.accept(answer, environment.now())
        if (answer.outcome != VideoControlOutcome.PREPARING) current.controlBegan = null
        if (answer.requiresReset) { startPicture(current, answer.actual); current.resetBegan = environment.now() }
    }

    /** The session goes on whatever comes of this. Only a saved host may be returned to. */
    private fun register(enrolled: EnrolledHost, current: Attempt) = background("knot-register") {
        val saved = try { registrar().save(enrolled, current.scope) } catch (error: HostRegistrar.RegistrationException) {
            change(current) { snapshot = snapshot.copy(notice = when (error.failure) {
                HostRegistrar.Failure.UNREADABLE -> SessionNotice.REGISTRATION_UNREADABLE
                HostRegistrar.Failure.FULL -> SessionNotice.REGISTRATION_FULL
                HostRegistrar.Failure.REFUSED -> SessionNotice.REGISTRATION_REFUSED
                HostRegistrar.Failure.NOT_SAVED -> SessionNotice.REGISTRATION_NOT_SAVED
            }) }
            return@background
        }
        synchronized(gate) {
            snapshot = snapshot.copy(savedHosts = saved.all)
            if (attempt !== current) return@background
            lifecycle.sessionStarted(saved.host.id)
            snapshot = snapshot.copy(notice = SessionNotice.REGISTERED)
        }
    }
    private fun registrar() = HostRegistrar(environment.store, viewerName, environment.dialer)

    private fun tick(current: Attempt) = synchronized(gate) {
        if (attempt !== current) return@synchronized
        val now = environment.now()
        fun hasPassed(began: Long?, seconds: Int) = began != null && now - began >= seconds * 1000L
        val phase = snapshot.phase
        when {
            phase == ViewerPhase.APPROVAL && hasPassed(phaseBegan, SessionDeadlines.APPROVAL_SECONDS) -> refuse(SessionEnd.Local.APPROVAL_TIMEOUT)
            hasPassed(if (phase == ViewerPhase.PREPARING) phaseBegan else current.resetBegan, SessionDeadlines.FIRST_IMAGE_SECONDS) ->
                refuse(SessionEnd.Local.NO_PICTURE)
            hasPassed(current.controlBegan, SessionDeadlines.VIDEO_CONTROL_SECONDS) -> refuse(SessionEnd.Local.NO_VIDEO_CONTROL_ANSWER)
            else -> adapt(current)
        }
    }

    /** Fits the host's encoder to the current network over the live connection. */
    private fun adapt(current: Attempt) {
        val actual = current.actual; val writer = current.writer
        if (!acceptsInput || !current.controlsVideo || !path.isUsable || actual == null || writer == null) return
        val network = NetworkClass.classify(current.hostAddress, path)
        val request = current.adapter.request(network, actual, environment.now()) ?: return
        current.controlBegan = environment.now()
        input.forget()
        writer.offer(request)
    }

    // Endings

    private fun failed(error: IOException, current: Attempt) = synchronized(gate) {
        if (attempt !== current) return@synchronized
        val refusal = (error as? HostRefusalException)?.code
        val mayReturn = (error as? NativeException)?.failure == NativeFailure.TRANSPORT || refusal == "capture" ||
            (snapshot.phase == ViewerPhase.APPROVAL && (refusal == "busy" || refusal == "timeout"))
        if (!mayReturn || lifecycle.recoveryHostId == null) return@synchronized refuse(SessionEnd.of(error))
        reopenSavedHost(environment.reconnectDelayMilliseconds(tries++))
    }
    private fun reopenSavedHost(delay: Long) {
        val host = snapshot.savedHosts.firstOrNull { it.id == lifecycle.recoveryHostId }
        if (host == null) refuse(SessionEnd.Local.UNKNOWN_HOST) else open(Start.Saved(host), delay)
    }
    /** Retrying would only repeat this, so it waits for the person. */
    private fun refuse(end: SessionEnd) { lifecycle.clearRecovery(); end(ViewerPhase.FAILED, end) }

    private fun end(next: ViewerPhase, reason: SessionEnd?) {
        teardown()
        show(next) { it.copy(end = reason) }
    }

    /** Ends the attempt without waiting for it. A host that shows its screen first hears to let go of everything. */
    private fun teardown() {
        val old = attempt ?: return
        attempt = null
        gate.notifyAll()
        val writer = old.writer
        if (writer != null && snapshot.phase == ViewerPhase.STREAMING) writer.finish(old.scope::close) else old.scope.close()
        environment.sink.suspend()
        input.forget(); input.setHostOs(null)
        snapshot = snapshot.copy(notice = null, retrySeconds = null, fingerprint = null, hostOs = null, isInputPaused = false)
    }

    private fun show(next: ViewerPhase, more: (ViewerSnapshot) -> ViewerSnapshot = { it }) {
        phaseBegan = environment.now()
        snapshot = more(snapshot.copy(phase = next, end = null))
    }
    /** Changes state for an attempt that is still the current one. An older one ends here. */
    private fun change(current: Attempt, body: () -> Unit) = synchronized(gate) {
        if (attempt !== current) fail(NativeFailure.TRANSPORT)
        body()
    }
}
