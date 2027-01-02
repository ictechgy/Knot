// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.media

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import io.knot.viewer.core.HostStore
import io.knot.viewer.core.SavedHost
import io.knot.viewer.core.SavedHostCodec
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** The list could not be read or written. Whatever was stored is still there, unchanged. */
class HostStoreException(cause: Exception?) : IOException("saved hosts are unavailable", cause)

/** Where the store's key lives. Only the JVM tests use another one than [KeystoreKey]. */
interface StoreKey {
    fun existing(): SecretKey?
    fun create(): SecretKey
}

/** An AES-256 key that Android's keystore never hands out, in secure hardware where there is some. */
class KeystoreKey(private val alias: String = "io.knot.viewer.hosts.v1") : StoreKey {
    override fun existing(): SecretKey? {
        val store = KeyStore.getInstance(PROVIDER).apply { load(null) }
        return if (store.containsAlias(alias)) store.getKey(alias, null) as? SecretKey ?: throw HostStoreException(null) else null
    }

    override fun create(): SecretKey {
        val purposes = KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        val spec = KeyGenParameterSpec.Builder(alias, purposes).setKeySize(256)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, PROVIDER).apply { init(spec) }.generateKey()
    }

    private companion object { const val PROVIDER = "AndroidKeyStore" }
}

/**
 * Up to sixteen saved hosts in one AES/GCM file. It fails closed: a file that cannot be
 * read for any reason is never replaced, because the hosts still trust the secrets in it.
 * A lost key counts as unreadable too.
 */
class EncryptedHostStore(private val file: File, private val key: StoreKey = KeystoreKey()) : HostStore {
    /** In the folder that Android leaves out of backups, because the key cannot move to another device. */
    constructor(context: Context) : this(File(context.noBackupFilesDir, "hosts.v1"))

    override fun load(): List<SavedHost> = synchronized(lock) { reporting { read() } }

    override fun save(hosts: List<SavedHost>) = synchronized(lock) {
        reporting {
            val plaintext = SavedHostCodec.encode(hosts)
            try {
                if (file.exists()) read() // Throws instead of letting the next line replace it.
                replace(seal(plaintext, if (file.exists()) requireKey() else key.existing() ?: key.create()))
            } finally {
                plaintext.fill(0)
            }
        }
    }

    private fun read(): List<SavedHost> {
        if (!file.exists()) return emptyList()
        if (file.length() !in MINIMUM_BYTES..MAXIMUM_BYTES) throw HostStoreException(null)
        val stored = file.readBytes()
        if (!stored.copyOf(HEADER.size).contentEquals(HEADER)) throw HostStoreException(null)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, requireKey(), GCMParameterSpec(TAG_BITS, stored, HEADER.size, IV_BYTES))
        cipher.updateAAD(HEADER)
        val start = HEADER.size + IV_BYTES
        val plaintext = cipher.doFinal(stored, start, stored.size - start)
        return try { SavedHostCodec.decode(plaintext) } finally { plaintext.fill(0) }
    }

    /** The keystore picks the nonce, a new one for every write. */
    private fun seal(plaintext: ByteArray, secret: SecretKey): ByteArray {
        val cipher = Cipher.getInstance(TRANSFORMATION).apply { init(Cipher.ENCRYPT_MODE, secret); updateAAD(HEADER) }
        if (cipher.iv.size != IV_BYTES) throw HostStoreException(null)
        return HEADER + cipher.iv + cipher.doFinal(plaintext)
    }

    /** All or nothing, also when the device loses power halfway. */
    private fun replace(bytes: ByteArray) {
        val next = File(file.path + ".new")
        FileOutputStream(next).use { it.write(bytes); it.fd.sync() }
        Files.move(next.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
    }

    private fun requireKey(): SecretKey = key.existing() ?: throw HostStoreException(null)

    /** The keystore reports trouble with checked and unchecked exceptions alike. */
    private inline fun <T> reporting(body: () -> T): T = try { body() } catch (error: Exception) {
        throw error as? HostStoreException ?: HostStoreException(error)
    }

    private companion object {
        /** One lock for the process, so that two stores on one file cannot interleave. */
        val lock = Any()
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val IV_BYTES = 12
        const val TAG_BITS = 128
        val HEADER = "KNOTHST1".toByteArray()
        val MINIMUM_BYTES = HEADER.size + IV_BYTES + TAG_BITS / 8L
        val MAXIMUM_BYTES = MINIMUM_BYTES + SavedHostCodec.MAXIMUM_BYTES
    }
}
