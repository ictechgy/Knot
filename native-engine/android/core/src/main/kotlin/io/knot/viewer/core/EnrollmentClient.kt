// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.io.Closeable
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetSocketAddress
import java.net.SocketTimeoutException
import java.security.SecureRandom

/** One side of one SPAKE2 attempt. The implementation owns the keys and never hands them out. */
interface PairingSession : Closeable {
    val message: ByteArray
    fun process(peer: ByteArray)
    fun seal(kind: Int, plaintext: ByteArray): ByteArray
    fun open(kind: Int, sealed: ByteArray): ByteArray
    /** Wipes the keys. More than one call is fine. */
    override fun close()

    fun interface Factory { fun client(password: ByteArray, slot: ByteArray): PairingSession }
}

/** What the person chose: a host, its 8-digit number, and whether to come back later. */
class PairingRequest private constructor(
    internal val candidate: EnrollmentCandidate?, internal val address: String?, internal val code: String, val remembers: Boolean,
) {
    constructor(candidate: EnrollmentCandidate, code: String, remembers: Boolean) : this(candidate, null, code, remembers)
    constructor(address: String, code: String, remembers: Boolean) : this(null, address, code, remembers)
}

/**
 * Finds hosts that show a number, and trades the number for one media invitation.
 * Wire-compatible with the Mac and Windows hosts. Every failure is an
 * [EnrollmentException], and building a client opens nothing.
 */
class EnrollmentClient(
    private val pairing: PairingSession.Factory, private val scope: CancelScope = CancelScope(), private val dialer: Dialer = Dialer.Direct,
) {
    /**
     * Everyone nearby that is showing a number, or only the host at [address], which ends the
     * search as soon as it answers. It asks three times, because the first question is easily
     * lost. Nothing in a question or a reply is secret, and no reply proves who sent it.
     */
    fun discover(address: String? = null): List<EnrollmentCandidate> = reporting {
        demandEnrollment(address == null || Invitation.isPrivateIpv4(address), EnrollmentFailure.INVALID_TARGET)
        val target = if (address == null) InetSocketAddress(BROADCAST, EnrollmentWire.DISCOVERY_PORT)
            else dialer.endpoint(address, EnrollmentWire.DISCOVERY_PORT)
        val nonce = ByteArray(EnrollmentWire.SLOT_BYTES).also(SecureRandom()::nextBytes)
        val query = EnrollmentWire.discoveryQuery(nonce); val found = LinkedHashMap<String, EnrollmentCandidate>()
        scope.own(DatagramSocket()).use { socket ->
            socket.broadcast = true
            repeat(QUESTIONS) {
                socket.send(DatagramPacket(query, query.size, target))
                collect(socket, nonce, address, found)
                if (address != null && found.isNotEmpty()) return@reporting found.values.toList()
            }
        }
        found.values.sortedWith(compareBy({ it.name }, { it.address }))
    }

    private fun collect(socket: DatagramSocket, nonce: ByteArray, address: String?, found: MutableMap<String, EnrollmentCandidate>) {
        val until = System.nanoTime() + INTERVAL_MILLISECONDS * 1_000_000
        while (true) {
            val remaining = (until - System.nanoTime()) / 1_000_000
            if (remaining <= 0) return
            socket.soTimeout = remaining.toInt()
            val packet = DatagramPacket(ByteArray(1025), 1025)
            try { socket.receive(packet) } catch (_: SocketTimeoutException) { return }
            val source = dialer.source(packet.address) ?: continue
            if (address != null && address != source) continue
            val host = try { EnrollmentWire.discoveryReply(packet.data.copyOf(packet.length), nonce, source) } catch (_: IOException) { continue }
            if (host.id in found || found.size < EnrollmentWire.CANDIDATE_LIMIT) found[host.id] = host
            if (address != null) return
        }
    }

    /** One number, one attempt. Only an offer that opened under the shared key can name an invitation. */
    fun enroll(request: PairingRequest, viewerName: String): EnrolledHost = reporting {
        val password = EnrollmentWire.password(request.code)
        try {
            val candidate = request.candidate ?: discover(request.address).firstOrNull() ?: throw EnrollmentException(EnrollmentFailure.TRANSPORT)
            pairing.client(password, candidate.slot).use { exchange(candidate, it, viewerName) }
        } finally { password.fill(0) }
    }

    private fun exchange(candidate: EnrollmentCandidate, crypto: PairingSession, viewerName: String): EnrolledHost {
        val confirmation = EnrollmentWire.confirmation(candidate.slot, viewerName)
        val began = System.nanoTime()
        fun elapsed() = (System.nanoTime() - began) / 1_000_000
        fun remaining() = (EXCHANGE_MILLISECONDS - elapsed()).also { demandEnrollment(it > 0, EnrollmentFailure.TRANSPORT) }
        // Plain TCP on purpose: SPAKE2 protects it, and it never becomes the media connection.
        return scope.own(SocketStream(dialer.endpoint(candidate.address, EnrollmentWire.ENROLLMENT_PORT))).use { stream ->
            fun receive(expected: EnrollmentFrame.Kind): ByteArray {
                val (kind, size) = EnrollmentFrame.header(stream.readExactly(5, remaining()))
                val payload = stream.readExactly(size, remaining())
                if (kind == EnrollmentFrame.Kind.ERROR) throw EnrollmentException(EnrollmentWire.error(payload))
                demandEnrollment(kind == expected)
                return payload
            }
            stream.start(remaining())
            val hello = EnrollmentFrame(EnrollmentFrame.Kind.CLIENT_HELLO, candidate.slot + crypto.message)
            stream.write(EnrollmentWire.preamble + hello.encoded(), remaining())
            val answer = receive(EnrollmentFrame.Kind.SERVER_HELLO)
            demandEnrollment(answer.copyOf(EnrollmentWire.SLOT_BYTES).contentEquals(candidate.slot))
            val sealed = authenticated {
                crypto.process(answer.copyOfRange(EnrollmentWire.SLOT_BYTES, answer.size))
                crypto.seal(EnrollmentFrame.Kind.CLIENT_CONFIRM.code, confirmation)
            }
            stream.write(EnrollmentFrame(EnrollmentFrame.Kind.CLIENT_CONFIRM, sealed).encoded(), remaining())
            val offered = receive(EnrollmentFrame.Kind.SERVER_OFFER)
            // Opening the offer is what proves that the host knows the number too.
            val plain = authenticated { crypto.open(EnrollmentFrame.Kind.SERVER_OFFER.code, offered) }
            val offer = try { EnrollmentWire.offer(plain, candidate) } finally { plain.fill(0) }
            demandEnrollment(elapsed() < offer.ttlMilliseconds, EnrollmentFailure.EXPIRED)
            EnrolledHost(candidate.name, offer.invitation)
        }
    }

    private fun <T> authenticated(body: () -> T): T =
        try { body() } catch (_: NativeException) { throw EnrollmentException(EnrollmentFailure.AUTHENTICATION) }

    private inline fun <T> reporting(body: () -> T): T = try { body() } catch (error: IOException) {
        throw when {
            scope.isClosed -> EnrollmentException(EnrollmentFailure.CANCELLED)
            error is EnrollmentException -> error
            error is NativeException && error.failure != NativeFailure.TRANSPORT -> EnrollmentException(EnrollmentFailure.INVALID_MESSAGE)
            else -> EnrollmentException(EnrollmentFailure.TRANSPORT)
        }
    }

    companion object {
        private const val BROADCAST = "255.255.255.255"
        private const val QUESTIONS = 3
        private const val INTERVAL_MILLISECONDS = 1000L
        /** One budget for the whole exchange, the same as on both hosts. */
        private const val EXCHANGE_MILLISECONDS = 10_000L
    }
}
