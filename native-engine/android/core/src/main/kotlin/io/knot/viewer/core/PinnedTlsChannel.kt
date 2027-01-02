// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.io.Closeable
import java.io.IOException
import java.net.Socket
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager

/**
 * The exact leaf certificate plus its validity, server purpose and name, decided offline.
 * No other anchor, no network fetch and no remembered trust.
 */
object CertificatePin {
    const val SERVER_NAME = "knot-native"
    private const val SERVER_AUTHENTICATION = "1.3.6.1.5.5.7.3.1"
    private const val DNS_NAME = 2

    /** Null when the peer is the pinned host. A matching pin never overrides the policy, and the refusals stay distinct. */
    fun refusal(leaf: X509Certificate?, pin: String): NativeException? = when {
        leaf == null -> NativeException(NativeFailure.CERTIFICATE_POLICY)
        Invitation.fingerprintOf(leaf.encoded) != pin -> CertificatePinMismatchException()
        !isAcceptable(leaf) -> NativeException(NativeFailure.CERTIFICATE_POLICY)
        else -> null
    }

    private fun isAcceptable(leaf: X509Certificate): Boolean = try {
        leaf.checkValidity()
        leaf.extendedKeyUsage.orEmpty().contains(SERVER_AUTHENTICATION) &&
            leaf.subjectAlternativeNames.orEmpty().any { it[0] == DNS_NAME && SERVER_NAME.equals(it[1] as? String, ignoreCase = true) }
    } catch (_: CertificateException) { // Also expired, and not valid yet.
        false
    }
}

private class PinnedTrustManager(private val pin: String) : X509TrustManager {
    @Volatile var isVerified = false
        private set

    /** Why the handshake was refused. The TLS library wraps what is thrown here beyond recognition. */
    @Volatile var refusal: NativeException? = null
        private set

    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
        refusal = CertificatePin.refusal(chain?.firstOrNull(), pin)
        refusal?.let { throw CertificateException(it.failure.name) }
        isVerified = true
    }
    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = throw CertificateException()
    override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
}

/** One fresh connection to a host. A session runs exactly one reader and one writer on it. */
interface NativeChannel : Closeable {
    fun start()
    fun readExactly(count: Int, milliseconds: Long): ByteArray
    fun send(packet: Packet)
    /** Synchronous and final: every pending and later call fails at once. */
    override fun close()
}

/** Only private and Tailscale IPv4 addresses. There is no host name to resolve. */
class PinnedTlsChannel(address: String, port: Int, pin: String, dialer: Dialer = Dialer.Direct) : NativeChannel {
    private val trust = PinnedTrustManager(pin)
    private val stream: SocketStream

    init {
        demand(Invitation.isPrivateIpv4(address) && port in 1..65535 && Invitation.isFingerprint(pin), NativeFailure.MALFORMED)
        stream = SocketStream(dialer.endpoint(address, port), ::secured)
    }
    constructor(invitation: Invitation, dialer: Dialer = Dialer.Direct) :
        this(invitation.address, invitation.port, invitation.certificateSha256, dialer)

    /** Returns only after the peer proved to be the pinned host, so nothing was sent to anyone else. */
    override fun start() = stream.start(CONNECT_MILLISECONDS)

    override fun readExactly(count: Int, milliseconds: Long): ByteArray {
        demand(count in 0..MAXIMUM_READ && milliseconds > 0, NativeFailure.OVERSIZED)
        return stream.readExactly(count, milliseconds)
    }
    override fun send(packet: Packet) {
        demand(packet.payload.size <= MAXIMUM_WRITE, NativeFailure.OVERSIZED)
        stream.write(packet.encoded(), WRITE_MILLISECONDS)
    }
    override fun close() = stream.close()

    private fun secured(raw: Socket): Socket {
        // A new context for every connection: a resumed session would skip the certificate.
        val context = SSLContext.getInstance("TLS").apply { init(null, arrayOf<TrustManager>(trust), SecureRandom()) }
        val socket = context.socketFactory.createSocket(raw, CertificatePin.SERVER_NAME, raw.port, true) as SSLSocket
        socket.enabledProtocols = socket.supportedProtocols.filter { it in protocols }.toTypedArray()
        socket.sslParameters = socket.sslParameters.apply { serverNames = listOf(SNIHostName(CertificatePin.SERVER_NAME)) }
        try { socket.startHandshake() } catch (error: IOException) { throw trust.refusal ?: error }
        demand(trust.isVerified, NativeFailure.CERTIFICATE_POLICY)
        return socket
    }

    companion object {
        const val CONNECT_MILLISECONDS = 10_000L
        const val WRITE_MILLISECONDS = 10_000L
        const val MAXIMUM_READ = 4_194_304
        const val MAXIMUM_WRITE = 4096
        private val protocols = setOf("TLSv1.2", "TLSv1.3")
    }
}
