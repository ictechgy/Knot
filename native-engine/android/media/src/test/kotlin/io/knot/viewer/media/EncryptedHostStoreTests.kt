// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.media

import io.knot.viewer.core.Invitation
import io.knot.viewer.core.SavedHost
import java.io.File
import java.nio.file.Path
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir

/** The file format and its refusals, with a software key. The real keystore needs a device. */
class EncryptedHostStoreTests {
    private class SoftwareKey : StoreKey {
        var key: SecretKey? = null
        var isBroken = false
        override fun existing(): SecretKey? { check(!isBroken) { "keystore" }; return key }
        override fun create(): SecretKey = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey().also { key = it }
    }

    @TempDir lateinit var folder: Path
    private val file: File get() = folder.resolve("hosts").toFile()
    private val key = SoftwareKey()
    private val store by lazy { EncryptedHostStore(file, key) }

    private fun token(seed: Int) = Invitation.encodeBase64Url(ByteArray(32) { seed.toByte() })
    private fun host(seed: Int) = SavedHost(token(seed), "PC $seed", (1..4).map { "192.168.$seed.$it" }, "ab".repeat(32), token(seed + 100))

    @Test fun `sixteen hosts with four addresses survive, encrypted`() {
        assertTrue(store.load().isEmpty()); assertFalse(file.exists())
        val hosts = (1..16).map(::host)
        store.save(hosts)
        assertEquals(hosts, EncryptedHostStore(file, key).load())
        val first = file.readBytes()
        assertFalse(String(first, Charsets.ISO_8859_1).contains("192.168") || String(first, Charsets.ISO_8859_1).contains(token(101)))
        store.save(hosts)
        assertFalse(first.contentEquals(file.readBytes())) // A new nonce every time.
        assertThrows(HostStoreException::class.java) { store.save(hosts + host(17)) }
        assertEquals(hosts, store.load())
        store.save(emptyList()); assertTrue(store.load().isEmpty())
        assertEquals(listOf(file.name), folder.toFile().list()!!.toList())
    }

    @Test fun `what cannot be read is never replaced`() {
        store.save(listOf(host(1)))
        val good = file.readBytes()
        fun refuses(name: String) {
            val before = file.readBytes()
            assertThrows(HostStoreException::class.java, { store.load() }, name)
            assertThrows(HostStoreException::class.java, { store.save(listOf(host(2))) }, name)
            assertArrayEquals(before, file.readBytes(), name)
        }
        val damaged = mapOf("ciphertext" to good.copyOf().also { it[40] = (it[40] + 1).toByte() }, "nonce" to good.copyOf().also { it[9] = (it[9] + 1).toByte() },
            "header" to good.copyOf().also { it[7] = '2'.code.toByte() }, "cut" to good.copyOf(good.size - 1), "empty" to ByteArray(0), "huge" to ByteArray(40_000))
        for ((name, bytes) in damaged) { file.writeBytes(bytes); refuses(name) }

        file.writeBytes(good)
        val real = key.key
        key.key = null; refuses("lost key"); assertEquals(null, key.key)
        key.create(); refuses("another key")
        key.key = real; key.isBroken = true; refuses("keystore error")
        key.isBroken = false
        assertEquals(listOf(host(1)), store.load())
    }
}
