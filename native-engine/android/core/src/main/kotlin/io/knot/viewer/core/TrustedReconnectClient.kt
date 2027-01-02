// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.io.IOException
import java.nio.ByteBuffer
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/** Proves a saved secret on the pinned trusted port and gets a one-use invitation. */
class TrustedReconnectClient(
    private val host: SavedHost, private val viewerName: String,
    private val scope: CancelScope = CancelScope(), private val dialer: Dialer = Dialer.Direct,
) {
    class Reconnect(/** With the route that worked first. */ val host: SavedHost, val invitation: Invitation)

    init { demand(Invitation.isValidLabel(viewerName), NativeFailure.MALFORMED) }

    /**
     * Tries each saved route in turn. Only an unreachable address moves on to the next one:
     * a wrong certificate, a refused proof or a busy host is an answer and ends it at once.
     */
    fun connect(): Reconnect {
        for (address in EndpointRoutePlanner.probeCandidates(host.address, host.addresses)) {
            val answer = try { prove("connect", address, "invitation") } catch (error: NativeException) {
                if (error.failure != NativeFailure.TRANSPORT || error is HostBusyException || scope.isClosed) throw error
                continue
            }
            val invitation = Invitation.parse(answer.string("invitation"))
            demand(invitation.address == address && invitation.certificateSha256 == host.certificateSha256, NativeFailure.TRUST)
            return Reconnect(host.reachedAt(address), invitation)
        }
        fail(NativeFailure.TRANSPORT)
    }

    /** Asks the host to forget this device. */
    fun revoke() = demand(prove("revoke", host.address, "ok").boolean("ok"), NativeFailure.TRUST)

    /** Hosts accept this only from a viewer that came in with an 8-digit number and is connected. */
    fun register(token: String) {
        val answer = exchange(host.address) { channel ->
            send(channel, mapOf("op" to "register", "id" to host.id, "name" to viewerName, "value" to token, "key" to host.secret))
            receive(channel, "ok")
        }
        demand(answer.boolean("ok"), NativeFailure.TRUST)
    }

    private fun prove(operation: String, address: String, answer: String): JsonObject = exchange(address) { channel ->
        send(channel, mapOf("op" to operation, "id" to host.id, "name" to viewerName, "value" to "", "key" to ""))
        val nonce = receive(channel, "nonce").string("nonce")
        demand(Invitation.isToken(nonce), NativeFailure.MALFORMED)
        val proof = proof(operation, host.id, nonce, viewerName, host.certificateSha256, Invitation.decodeBase64Url(host.secret))
        send(channel, mapOf("proof" to Invitation.encodeBase64Url(proof)))
        receive(channel, answer)
    }

    private fun exchange(address: String, body: (NativeChannel) -> JsonObject): JsonObject =
        scope.own(PinnedTlsChannel(address, PORT, host.certificateSha256, dialer)).use { it.start(); body(it) }

    private fun send(channel: NativeChannel, fields: Map<String, Any>) = channel.send(Packet(PacketKind.HELLO, StrictJson.encode(fields)))

    private fun receive(channel: NativeChannel, key: String): JsonObject {
        val header = channel.readExactly(Packet.HEADER_BYTES, ANSWER_MILLISECONDS)
        val kind = PacketKind.of(header[0]); val length = ByteBuffer.wrap(header).getInt(1)
        val isExpected = (kind == PacketKind.HELLO && length in 1..MAXIMUM_ANSWER) || (kind == PacketKind.ERROR && length in 1..128)
        demand(isExpected, NativeFailure.MALFORMED)
        val payload = channel.readExactly(length, ANSWER_MILLISECONDS)
        if (kind == PacketKind.HELLO) return StrictJson.parse(payload, setOf(key), MAXIMUM_ANSWER)
        when (StrictJson.parse(payload, setOf("code"), 128).string("code")) {
            "rejected" -> fail(NativeFailure.TRUST)
            "busy" -> throw HostBusyException()
            else -> fail(NativeFailure.MALFORMED)
        }
    }

    companion object {
        const val PORT = 48635
        private const val MAXIMUM_ANSWER = 4096
        private const val ANSWER_MILLISECONDS = 10_000L

        /** HMAC-SHA256 over the transcript that both hosts check. The pin in it ties the proof to this host. */
        fun proof(operation: String, hostId: String, nonce: String, viewerName: String, pin: String, secret: ByteArray): ByteArray =
            Mac.getInstance("HmacSHA256").apply { init(SecretKeySpec(secret, "HmacSHA256")) }
                .doFinal("KnotNativeTrusted:v1\n$operation\n$hostId\n$nonce\n$viewerName\n$pin".toByteArray())
    }
}

/**
 * Registers this device with the host on screen and saves it, as one step: a host never
 * keeps a device that could not store its own half.
 */
class HostRegistrar(private val store: HostStore, private val viewerName: String, private val dialer: Dialer = Dialer.Direct) {
    enum class Failure { UNREADABLE, FULL, REFUSED, NOT_SAVED }
    class RegistrationException(val failure: Failure) : IOException(failure.name)
    class Saved(val host: SavedHost, val all: List<SavedHost>)

    /** A host that is already saved keeps its credential and is registered again, in case it had removed it. */
    fun save(enrolled: EnrolledHost, scope: CancelScope = CancelScope()): Saved {
        // Read before the host hears anything. An unreadable list is left alone.
        val saved = attempt(Failure.UNREADABLE) { store.load() }
        val invitation = enrolled.invitation
        val known = saved.firstOrNull { it.certificateSha256 == invitation.certificateSha256 }
        if (known == null && saved.size >= SavedHost.MAXIMUM_HOSTS) throw RegistrationException(Failure.FULL)
        val host = known?.reachedAt(invitation.address) ?: SavedHost(invitation, enrolled.name)
        try { TrustedReconnectClient(host, viewerName, scope, dialer).register(invitation.token) } catch (error: NativeException) {
            // A lost answer leaves open whether the host stored it. A refusal does not.
            if (known == null && error.failure != NativeFailure.TRUST) undo(host)
            throw RegistrationException(Failure.REFUSED)
        }
        return try { Saved(host, attempt(Failure.NOT_SAVED) { store.upsert(host) }) } catch (error: RegistrationException) {
            if (known == null) undo(host)
            throw error
        }
    }

    /** One attempt on its own, because the session may be ending and must not take this along. */
    fun undo(host: SavedHost) = background("knot-revoke") { TrustedReconnectClient(host, viewerName, dialer = dialer).revoke() }

    private fun <T> attempt(failure: Failure, body: () -> T): T =
        try { body() } catch (_: Exception) { throw RegistrationException(failure) }
}

/** Runs [body] on its own thread. An I/O failure only ends it. */
internal fun background(name: String, body: () -> Unit): Thread =
    Thread({ try { body() } catch (_: IOException) { } }, name).apply { isDaemon = true; start() }
