// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.pairing

import io.knot.viewer.core.NativeException
import io.knot.viewer.core.NativeFailure
import io.knot.viewer.core.PairingSession

/** The entry points of `knot_pairing_jni.cpp`. Status codes are those of `knot_pairing.h`. */
internal object PairingLibrary {
    const val ABI_VERSION = 2

    init {
        System.loadLibrary("knot_pairing_jni")
        check(abiVersion() == ABI_VERSION) { "pairing library ABI ${abiVersion()}" }
    }

    external fun abiVersion(): Int
    external fun create(isServer: Boolean, password: ByteArray, slot: ByteArray): Long
    external fun message(handle: Long, output: ByteArray): Int
    external fun process(handle: Long, peer: ByteArray): Int
    external fun seal(handle: Long, kind: Int, plaintext: ByteArray, output: ByteArray): Int
    external fun open(handle: Long, kind: Int, sealed: ByteArray, output: ByteArray): Int
    external fun close(handle: Long)
}

/**
 * One SPAKE2 attempt in BoringSSL. The native context owns the keys; they never reach the
 * JVM. Any failure wipes the context, so a half-processed attempt cannot be used again,
 * and [close] wipes it after success.
 */
class NativePairingSession private constructor(isServer: Boolean, password: ByteArray, slot: ByteArray) : PairingSession {
    private val gate = Any()
    private var handle = 0L
    override val message: ByteArray

    /** False as soon as the keys are gone. */
    val isOpen: Boolean get() = synchronized(gate) { handle != 0L }

    init {
        val isNumber = password.size == PASSWORD_BYTES && password.all { it in '0'.code..'9'.code }
        if (!isNumber || slot.size != SLOT_BYTES) throw NativeException(NativeFailure.MALFORMED)
        handle = PairingLibrary.create(isServer, password, slot)
        if (handle == 0L) throw NativeException(NativeFailure.STATE)
        message = ByteArray(MESSAGE_BYTES).also { bytes -> use { PairingLibrary.message(it, bytes) } }
    }

    override fun process(peer: ByteArray) = use { PairingLibrary.process(it, peer) }

    override fun seal(kind: Int, plaintext: ByteArray): ByteArray {
        val sealed = ByteArray(plaintext.size + SEAL_OVERHEAD)
        use { PairingLibrary.seal(it, kind, plaintext, sealed) }
        return sealed
    }

    override fun open(kind: Int, sealed: ByteArray): ByteArray {
        val plaintext = ByteArray(maxOf(0, sealed.size - SEAL_OVERHEAD))
        use { PairingLibrary.open(it, kind, sealed, plaintext) }
        return plaintext
    }

    override fun close() = synchronized(gate) {
        val open = handle
        handle = 0L
        if (open != 0L) PairingLibrary.close(open)
    }

    /** The last resort for an attempt that nobody closed. */
    @Suppress("unused", "ProtectedInFinal")
    protected fun finalize() = close()

    /** One call at a time, and the first failure is the last call. */
    private fun use(call: (Long) -> Int) = synchronized(gate) {
        if (handle == 0L) throw NativeException(NativeFailure.STATE)
        val status = call(handle)
        if (status != STATUS_OK) {
            close()
            throw NativeException(if (status == STATUS_AUTHENTICATION) NativeFailure.TRUST else NativeFailure.MALFORMED)
        }
    }

    companion object : PairingSession.Factory {
        private const val PASSWORD_BYTES = 8
        private const val SLOT_BYTES = 16
        private const val MESSAGE_BYTES = 32
        private const val SEAL_OVERHEAD = 28
        private const val STATUS_OK = 0
        private const val STATUS_AUTHENTICATION = -2

        /** The viewer's side. */
        override fun client(password: ByteArray, slot: ByteArray): NativePairingSession = NativePairingSession(false, password, slot)

        /** A host's side, which only the tests need. */
        internal fun server(password: ByteArray, slot: ByteArray): NativePairingSession = NativePairingSession(true, password, slot)
    }
}
