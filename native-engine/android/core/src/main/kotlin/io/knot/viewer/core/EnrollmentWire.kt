// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.nio.ByteBuffer

/** A host that shows a number right now. Name and address are only hints until the number proves it. */
class EnrollmentCandidate(val address: String, slot: ByteArray, val name: String) {
    private val slotBytes = slot.copyOf()
    val slot: ByteArray get() = slotBytes.copyOf()
    /** A new number is a new candidate. */
    val id: String get() = "$address:${Invitation.encodeBase64Url(slotBytes)}"

    init {
        demandEnrollment(Invitation.isPrivateIpv4(address) && slot.size == EnrollmentWire.SLOT_BYTES && Invitation.isValidLabel(name),
            EnrollmentFailure.INVALID_TARGET)
    }
}

/** A host that proved over SPAKE2 that it shows the same number. The name comes from discovery and is not authenticated. */
class EnrolledHost(val name: String, val invitation: Invitation)

internal fun demandEnrollment(condition: Boolean, failure: EnrollmentFailure = EnrollmentFailure.INVALID_MESSAGE) {
    if (!condition) throw EnrollmentException(failure)
}

/** Kotlin counterpart of `EnrollmentProtocol.swift` and `EnrollmentProtocol.cs`. */
object EnrollmentWire {
    const val ENROLLMENT_PORT = 48632
    const val DISCOVERY_PORT = 48633
    const val CANDIDATE_LIMIT = 16
    const val SLOT_BYTES = 16
    const val MESSAGE_BYTES = 32
    const val CONFIRM_LIMIT = 484
    const val OFFER_LIMIT = 3072
    val preamble: ByteArray get() = "KNOTP2\u0000\u0000".toByteArray()
    val discoveryPrefix: ByteArray get() = "KNOTD2\u0000\u0000".toByteArray()

    fun password(code: String): ByteArray {
        demandEnrollment(code.length == 8 && code.all { it in '0'..'9' }, EnrollmentFailure.INVALID_CODE)
        return code.toByteArray()
    }

    fun discoveryQuery(nonce: ByteArray): ByteArray = discoveryPrefix + nonce.also { demandEnrollment(it.size == SLOT_BYTES) }

    fun discoveryReply(bytes: ByteArray, nonce: ByteArray, source: String): EnrollmentCandidate {
        val json = StrictJson.parse(bytes, setOf("v", "nonce", "slot", "name", "port"), 1024)
        demandEnrollment(json.integer("v") == 2L && identifier(json.string("nonce")).contentEquals(nonce) &&
            json.integer("port") == ENROLLMENT_PORT.toLong())
        return EnrollmentCandidate(source, identifier(json.string("slot")), json.string("name"))
    }

    fun confirmation(slot: ByteArray, viewerName: String): ByteArray {
        demandEnrollment(slot.size == SLOT_BYTES && Invitation.isValidLabel(viewerName))
        return StrictJson.encode(mapOf("v" to 2, "slot" to Invitation.encodeBase64Url(slot), "name" to viewerName, "permissions" to "screen,input,files"))
            .also { demandEnrollment(it.size <= CONFIRM_LIMIT) }
    }

    /** What the host sealed for this viewer alone, and for how many milliseconds it is good. */
    class Offer(val invitation: Invitation, val ttlMilliseconds: Int)

    fun offer(bytes: ByteArray, candidate: EnrollmentCandidate): Offer {
        val json = StrictJson.parse(bytes, setOf("v", "slot", "grant", "invitation", "ttlMs"), OFFER_LIMIT)
        demandEnrollment(json.integer("v") == 2L && identifier(json.string("slot")).contentEquals(candidate.slot))
        identifier(json.string("grant"))
        val invitation = Invitation.parse(json.string("invitation"))
        demandEnrollment(invitation.address == candidate.address, EnrollmentFailure.INVALID_TARGET)
        return Offer(invitation, json.integer("ttlMs", 1..30_000))
    }

    fun error(payload: ByteArray): EnrollmentFailure = when (StrictJson.parse(payload, setOf("code"), 128).string("code")) {
        "auth" -> EnrollmentFailure.AUTHENTICATION
        "expired" -> EnrollmentFailure.EXPIRED
        "busy" -> EnrollmentFailure.BUSY
        "closed" -> EnrollmentFailure.CANCELLED
        else -> EnrollmentFailure.INVALID_MESSAGE
    }

    private fun identifier(text: String): ByteArray = Invitation.decodeBase64Url(text).also { demandEnrollment(it.size == SLOT_BYTES) }
}

class EnrollmentFrame(val kind: Kind, val payload: ByteArray) {
    enum class Kind(val code: Int, internal val sizes: IntRange) {
        CLIENT_HELLO(1, 48..48), SERVER_HELLO(2, 48..48), CLIENT_CONFIRM(3, 29..512), SERVER_OFFER(4, 29..4096), ERROR(0x7f, 1..128)
    }
    init { demandEnrollment(payload.size in kind.sizes) }

    fun encoded(): ByteArray = ByteBuffer.allocate(5 + payload.size).put(kind.code.toByte()).putInt(payload.size).put(payload).array()

    companion object {
        /** The kind and size that follow, checked before anything is allocated for them. */
        fun header(bytes: ByteArray): Pair<Kind, Int> {
            val kind = Kind.entries.firstOrNull { it.code == bytes[0].toInt() }; val size = ByteBuffer.wrap(bytes).getInt(1)
            demandEnrollment(kind != null && size in kind.sizes)
            return Pair(kind!!, size)
        }
    }
}
