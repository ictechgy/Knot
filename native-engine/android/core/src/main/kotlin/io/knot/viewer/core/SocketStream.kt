// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.io.Closeable
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit

/** How a private address is reached. Only the loopback tests replace [Direct]. */
interface Dialer {
    fun endpoint(address: String, port: Int): InetSocketAddress
    /** The address a datagram came from, or null to ignore it. */
    fun source(peer: InetAddress): String?

    object Direct : Dialer {
        override fun endpoint(address: String, port: Int): InetSocketAddress {
            demand(Invitation.isPrivateIpv4(address), NativeFailure.MALFORMED) // So nothing is ever looked up by name.
            return InetSocketAddress(address, port)
        }
        override fun source(peer: InetAddress): String? = peer.hostAddress
    }
}

/** Everything one attempt opened. Closing it makes every blocked call in it fail at once. */
class CancelScope : Closeable {
    private val owned = ArrayList<Closeable>()
    var isClosed = false
        @Synchronized get
        private set

    /** Closes [resource] right away when the attempt is already over. */
    fun <T : Closeable> own(resource: T): T {
        val isLate = synchronized(this) { if (!isClosed) owned += resource; isClosed }
        if (isLate) { resource.close(); fail(NativeFailure.TRANSPORT) }
        return resource
    }

    override fun close() {
        val resources = synchronized(this) { isClosed = true; owned.toList().also { owned.clear() } }
        resources.forEach { try { it.close() } catch (_: IOException) { } }
    }
}

/** One timer thread for the whole process. It starts with the first connection and leaves when idle. */
internal object Watchdog {
    private val timer by lazy {
        ScheduledThreadPoolExecutor(1) { Thread(it, "knot-watchdog").apply { isDaemon = true } }.apply {
            removeOnCancelPolicy = true
            setKeepAliveTime(10, TimeUnit.SECONDS)
            allowCoreThreadTimeOut(true)
        }
    }
    fun after(milliseconds: Long, action: () -> Unit): ScheduledFuture<*> = timer.schedule(action, milliseconds, TimeUnit.MILLISECONDS)
}

/**
 * One fresh TCP connection, with or without TLS, and a wall-clock deadline on every call.
 * Constructing it opens nothing. Any failure closes it for good.
 */
internal class SocketStream(private val endpoint: InetSocketAddress, private val secure: (Socket) -> Socket = { it }) : Closeable {
    private val gate = Any()
    private var raw: Socket? = null
    private var isClosed = false
    private lateinit var socket: Socket
    private lateinit var input: InputStream
    private lateinit var output: OutputStream

    fun start(milliseconds: Long) = guarded(milliseconds) {
        val fresh = Socket()
        synchronized(gate) {
            demand(raw == null, NativeFailure.STATE)
            if (isClosed) fail(NativeFailure.TRANSPORT)
            raw = fresh
        }
        fresh.tcpNoDelay = true // Pointer packets are tiny and must not wait for an ACK.
        fresh.connect(endpoint, milliseconds.toInt())
        socket = secure(fresh)
        input = socket.getInputStream(); output = socket.getOutputStream()
    }

    /** The deadline covers the whole message, so a peer that trickles bytes cannot stretch it. */
    fun readExactly(count: Int, milliseconds: Long): ByteArray = closingOnFailure {
        val deadline = System.nanoTime() + milliseconds * 1_000_000
        val bytes = ByteArray(count)
        var filled = 0
        while (filled < count) {
            val remaining = (deadline - System.nanoTime()) / 1_000_000
            if (remaining <= 0) throw SocketTimeoutException()
            socket.soTimeout = remaining.toInt()
            val read = input.read(bytes, filled, count - filled)
            if (read < 0) throw EOFException()
            filled += read
        }
        bytes
    }

    fun write(bytes: ByteArray, milliseconds: Long) = guarded(milliseconds) { output.write(bytes); output.flush() }

    /**
     * Synchronous and final, from any thread. It closes the TCP socket underneath TLS,
     * because a polite TLS goodbye would wait for a writer that is stuck.
     */
    override fun close() {
        val open = synchronized(gate) { isClosed = true; raw }
        try { open?.close() } catch (_: IOException) { }
    }

    /** Java sockets have no write or handshake deadline of their own. */
    private fun <T> guarded(milliseconds: Long, body: () -> T): T = closingOnFailure {
        val alarm = Watchdog.after(milliseconds, ::close)
        try { body() } finally { alarm.cancel(false) }
    }

    private inline fun <T> closingOnFailure(body: () -> T): T = try { body() } catch (error: IOException) {
        close()
        throw error as? NativeException ?: NativeException(NativeFailure.TRANSPORT)
    }
}
