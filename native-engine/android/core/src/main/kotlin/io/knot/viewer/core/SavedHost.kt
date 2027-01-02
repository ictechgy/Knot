// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.security.SecureRandom

/** A computer this device may reconnect to without a person at the other end. It never prints its secret. */
class SavedHost(
    val id: String, val name: String,
    /** The route that worked last comes first. At most four, all private or Tailscale. */
    val addresses: List<String>,
    val certificateSha256: String, internal val secret: String,
) {
    init {
        demand(Invitation.isToken(id) && Invitation.isToken(secret) && Invitation.isValidLabel(name) &&
            Invitation.isFingerprint(certificateSha256) && addresses.isNotEmpty(), NativeFailure.MALFORMED)
        demand(EndpointRoutePlanner.normalize(addresses[0], addresses.drop(1)) == addresses, NativeFailure.MALFORMED)
    }
    /** A new identity for the host of an authenticated invitation. */
    constructor(invitation: Invitation, name: String) :
        this(randomToken(), name, listOf(invitation.address), invitation.certificateSha256, randomToken())

    val address: String get() = addresses[0]

    /** Same credential, with the route that just authenticated moved to the front. */
    fun reachedAt(address: String): SavedHost =
        SavedHost(id, name, EndpointRoutePlanner.recordAuthenticated(address, addresses), certificateSha256, secret)

    private val fields get() = listOf(id, name, addresses, certificateSha256, secret)
    override fun equals(other: Any?) = other is SavedHost && fields == other.fields
    override fun hashCode() = id.hashCode()
    override fun toString() = "SavedHost($name)"

    companion object {
        const val MAXIMUM_HOSTS = 16
        private val random by lazy { SecureRandom() }
        private fun randomToken() = Invitation.encodeBase64Url(ByteArray(32).also(random::nextBytes))
    }
}

/** What is stored: one strict JSON object per line, at most sixteen. The store encrypts it. */
object SavedHostCodec {
    const val MAXIMUM_BYTES = 32_768
    private val keys = setOf("id", "name", "addresses", "certificateSHA256", "secret")

    fun encode(hosts: List<SavedHost>): ByteArray {
        demand(hosts.size <= SavedHost.MAXIMUM_HOSTS && hosts.distinctBy { it.id }.size == hosts.size, NativeFailure.OVERSIZED)
        val lines = hosts.map {
            String(StrictJson.encode(mapOf("id" to it.id, "name" to it.name, "addresses" to it.addresses.joinToString(","),
                "certificateSHA256" to it.certificateSha256, "secret" to it.secret)))
        }
        return lines.joinToString("\n").toByteArray().also { demand(it.size <= MAXIMUM_BYTES, NativeFailure.OVERSIZED) }
    }

    /** Fails on anything [encode] would not have written, instead of dropping what it cannot read. */
    fun decode(bytes: ByteArray): List<SavedHost> {
        demand(bytes.size <= MAXIMUM_BYTES, NativeFailure.MALFORMED)
        if (bytes.isEmpty()) return emptyList()
        val lines = (StrictJson.decodeUtf8(bytes) ?: fail(NativeFailure.MALFORMED)).split('\n')
        demand(lines.size <= SavedHost.MAXIMUM_HOSTS, NativeFailure.MALFORMED)
        val hosts = lines.map { line ->
            val json = StrictJson.parse(line.toByteArray(), keys, MAXIMUM_BYTES)
            SavedHost(json.string("id"), json.string("name"), json.string("addresses").split(','),
                json.string("certificateSHA256"), json.string("secret"))
        }
        demand(hosts.distinctBy { it.id }.size == hosts.size, NativeFailure.MALFORMED)
        return hosts
    }
}

/** Saved hosts on this device. Both calls throw when the list cannot be read, and [save] then changes nothing. */
interface HostStore {
    fun load(): List<SavedHost>
    fun save(hosts: List<SavedHost>)
}

/** Adds the host, or replaces the one with the same identity in place. Returns the whole new list. */
fun HostStore.upsert(host: SavedHost): List<SavedHost> {
    val hosts = load()
    val updated = if (hosts.any { it.id == host.id }) hosts.map { if (it.id == host.id) host else it } else hosts + host
    save(updated)
    return updated
}

fun HostStore.remove(id: String): List<SavedHost> = load().filter { it.id != id }.also(::save)
