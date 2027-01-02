// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.pairing

import io.knot.viewer.core.Dialer
import io.knot.viewer.core.EnrolledHost
import io.knot.viewer.core.EnrollmentCandidate
import io.knot.viewer.core.EnrollmentClient
import io.knot.viewer.core.EnrollmentException
import io.knot.viewer.core.EnrollmentFailure
import io.knot.viewer.core.EnrollmentFrame
import io.knot.viewer.core.EnrollmentWire
import io.knot.viewer.core.Invitation
import io.knot.viewer.core.NativeException
import io.knot.viewer.core.NativeFailure
import io.knot.viewer.core.PairingRequest
import io.knot.viewer.core.StrictJson
import java.io.DataInputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/** Kotlin through JNI into the real BoringSSL SPAKE2, on this computer's JVM. Numbers and tokens are made up. */
class PairingJniIntegrationTests {
    private val slot = ByteArray(16) { (it + 1).toByte() }
    private val confirm = EnrollmentFrame.Kind.CLIENT_CONFIRM.code
    private val offer = EnrollmentFrame.Kind.SERVER_OFFER.code

    private fun pair(clientCode: String = "12345678", serverCode: String = clientCode, serverSlot: ByteArray = slot): Pair<NativePairingSession, NativePairingSession> {
        val client = NativePairingSession.client(clientCode.toByteArray(), slot)
        val server = NativePairingSession.server(serverCode.toByteArray(), serverSlot)
        server.process(client.message); client.process(server.message)
        return Pair(client, server)
    }
    private fun failure(body: () -> Unit): NativeFailure = assertThrows(NativeException::class.java) { body() }.failure

    @Test fun `both sides derive the same keys from the same number`() {
        assertEquals(PairingLibrary.ABI_VERSION, PairingLibrary.abiVersion())
        val (client, server) = pair()
        assertEquals(32, client.message.size); assertFalse(client.message.contentEquals(server.message))
        val confirmation = ByteArray(484) { it.toByte() }; val answer = ByteArray(3072) { (it * 7).toByte() }
        val sealed = client.seal(confirm, confirmation)
        assertEquals(512, sealed.size); assertArrayEquals(confirmation, server.open(confirm, sealed))
        assertArrayEquals(answer, client.open(offer, server.seal(offer, answer)))
        client.close(); client.close(); server.close()
        assertFalse(client.isOpen || server.isOpen)
        assertEquals(NativeFailure.STATE, failure { client.seal(confirm, confirmation) })
    }

    @Test fun `every attempt has fresh messages`() {
        val messages = (1..4).map { NativePairingSession.client("12345678".toByteArray(), slot).use { side -> side.message.toList() } }
        assertEquals(4, messages.toSet().size)
    }

    @Test fun `another number, another slot or a changed byte is refused and wipes the keys`() {
        val (client, server) = pair(serverCode = "12345679")
        assertEquals(NativeFailure.TRUST, failure { server.open(confirm, client.seal(confirm, ByteArray(40))) })
        assertFalse(server.isOpen); assertEquals(NativeFailure.STATE, failure { server.seal(offer, ByteArray(40)) })
        client.close()

        val (first, second) = pair(serverSlot = ByteArray(16))
        assertEquals(NativeFailure.TRUST, failure { second.open(confirm, first.seal(confirm, ByteArray(40))) })
        first.close()

        val (viewer, host) = pair()
        val changed = viewer.seal(confirm, ByteArray(40)).also { it[30] = (it[30] + 1).toByte() }
        assertEquals(NativeFailure.TRUST, failure { host.open(confirm, changed) })
        assertFalse(host.isOpen); viewer.close()
    }

    @Test fun `wrong sizes, order and kinds never reach the cipher`() {
        for (code in listOf("1234567", "123456789", "1234567a", "")) assertEquals(NativeFailure.MALFORMED, failure { NativePairingSession.client(code.toByteArray(), slot) })
        assertEquals(NativeFailure.MALFORMED, failure { NativePairingSession.client("12345678".toByteArray(), ByteArray(15)) })
        val early = NativePairingSession.client("12345678".toByteArray(), slot)
        failure { early.seal(confirm, ByteArray(4)) }
        assertFalse(early.isOpen)
        val short = NativePairingSession.client("12345678".toByteArray(), slot)
        assertEquals(NativeFailure.MALFORMED, failure { short.process(ByteArray(31)) }); assertFalse(short.isOpen)
        val attempts = listOf<(NativePairingSession) -> Unit>({ it.seal(confirm, ByteArray(0)) }, { it.seal(confirm, ByteArray(485)) },
            { it.seal(9, ByteArray(4)) }, { it.open(offer, ByteArray(28)) }, { it.open(offer, ByteArray(3101)) }, { it.seal(offer, ByteArray(4)) })
        for ((index, attempt) in attempts.withIndex()) {
            val (client, server) = pair()
            failure { attempt(client) }
            assertFalse(client.isOpen, "$index"); server.close()
        }
    }

    // The real enrollment client, over a real socket, against a host's side of the same library.

    private val invitation = "knot-native:v1:" + Invitation.encodeBase64Url(StrictJson.encode(mapOf("v" to 1, "address" to "192.168.0.20", "port" to 48631,
        "certificateSHA256" to "ab".repeat(32), "token" to Invitation.encodeBase64Url(ByteArray(32) { 5 }))))

    /** Answers one viewer and reports the name it confirmed, or null when the number was wrong. */
    private fun serveOnce(server: ServerSocket, code: String): CompletableFuture<String?> = CompletableFuture.supplyAsync {
        server.accept().use { socket ->
            socket.soTimeout = 10_000
            val input = DataInputStream(socket.getInputStream()); val output = socket.getOutputStream()
            fun receive(kind: EnrollmentFrame.Kind): ByteArray {
                val (found, size) = EnrollmentFrame.header(ByteArray(5).also(input::readFully))
                check(found == kind)
                return ByteArray(size).also(input::readFully)
            }
            check(ByteArray(8).also(input::readFully).contentEquals(EnrollmentWire.preamble))
            val hello = receive(EnrollmentFrame.Kind.CLIENT_HELLO)
            NativePairingSession.server(code.toByteArray(), slot).use { crypto ->
                output.write(EnrollmentFrame(EnrollmentFrame.Kind.SERVER_HELLO, slot + crypto.message).encoded())
                crypto.process(hello.copyOfRange(16, 48))
                val confirmation = try { crypto.open(confirm, receive(EnrollmentFrame.Kind.CLIENT_CONFIRM)) } catch (_: NativeException) {
                    output.write(EnrollmentFrame(EnrollmentFrame.Kind.ERROR, """{"code":"auth"}""".toByteArray()).encoded())
                    return@supplyAsync null
                }
                val id = Invitation.encodeBase64Url(slot)
                val answer = StrictJson.encode(mapOf("v" to 2, "slot" to id, "grant" to id, "invitation" to invitation, "ttlMs" to 30_000))
                output.write(EnrollmentFrame(EnrollmentFrame.Kind.SERVER_OFFER, crypto.seal(offer, answer)).encoded())
                StrictJson.parse(confirmation, setOf("v", "slot", "name", "permissions"), 484).string("name")
            }
        }
    }

    private fun enroll(typed: String, shown: String): Pair<Result<EnrolledHost>, String?> =
        ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { server ->
            val host = serveOnce(server, shown)
            val dialer = object : Dialer {
                override fun endpoint(address: String, port: Int): InetSocketAddress {
                    check(address == "192.168.0.20" && port == 48632)
                    return InetSocketAddress(server.inetAddress, server.localPort)
                }
                override fun source(peer: InetAddress): String? = null
            }
            val request = PairingRequest(EnrollmentCandidate("192.168.0.20", slot, "Synthetic Mac"), typed, remembers = false)
            val result = runCatching { EnrollmentClient(NativePairingSession, dialer = dialer).enroll(request, "Phone") }
            Pair(result, host.get(10, TimeUnit.SECONDS))
        }

    @Test fun `the right number brings back the host's invitation`() {
        val (result, name) = enroll("12345678", "12345678")
        assertEquals("192.168.0.20", result.getOrThrow().invitation.address); assertEquals("Phone", name)
    }

    @Test fun `a wrong number brings back nothing`() {
        val (result, name) = enroll("12345678", "87654321")
        assertEquals(EnrollmentFailure.AUTHENTICATION, (result.exceptionOrNull() as EnrollmentException).failure); assertTrue(name == null)
    }
}
