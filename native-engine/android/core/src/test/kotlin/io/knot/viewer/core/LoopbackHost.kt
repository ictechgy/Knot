// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.io.Closeable
import java.io.DataInputStream
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.file.Path
import java.security.KeyStore
import java.security.cert.X509Certificate
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket

private val loopback: InetAddress = InetAddress.getLoopbackAddress()

internal fun await(what: String, condition: () -> Boolean) {
    val until = System.nanoTime() + TimeUnit.SECONDS.toNanos(10)
    while (!condition()) {
        if (System.nanoTime() > until) throw AssertionError("timed out waiting for $what")
        Thread.sleep(5)
    }
}

/** A throwaway certificate made by the JDK's own `keytool`, in a folder that the test deletes. */
internal class TestIdentity(folder: Path, name: String, vararg extensions: String = arrayOf("EKU=serverAuth", "SAN=dns:knot-native"), validFrom: String = "-1d") {
    val certificate: X509Certificate
    val pin: String get() = Invitation.fingerprintOf(certificate.encoded)
    val context: SSLContext

    init {
        val file = folder.resolve("$name.p12"); val password = "synthetic-only"
        val tool = Path.of(System.getProperty("java.home"), "bin", "keytool").toString()
        val command = listOf(tool, "-genkeypair", "-alias", "host", "-keyalg", "EC", "-groupname", "secp256r1", "-dname", "CN=knot-native", "-startdate", validFrom,
            "-validity", "3", "-storetype", "PKCS12", "-keystore", file.toString(), "-storepass", password) + extensions.flatMap { listOf("-ext", it) }
        val process = ProcessBuilder(command).redirectErrorStream(true).start()
        val output = process.inputStream.readBytes().decodeToString()
        check(process.waitFor() == 0) { output }
        val store = KeyStore.getInstance("PKCS12").apply { file.toFile().inputStream().use { load(it, password.toCharArray()) } }
        certificate = store.getCertificate("host") as X509Certificate
        val keys = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply { init(store, password.toCharArray()) }
        context = SSLContext.getInstance("TLS").apply { init(keys.keyManagers, null, null) }
    }
}

/** Sends private addresses to loopback ports that the system picked, and writes down who was dialed. */
internal class LoopbackDialer : Dialer {
    private val routes = HashMap<Pair<String, Int>, Int>()
    val dialed = CopyOnWriteArrayList<Pair<String, Int>>()

    fun route(address: String, port: Int, to: Int) = synchronized(routes) { routes[address to port] = to }
    /** A port that was just closed refuses at once, like a computer that is off. */
    fun unreachable(address: String, port: Int) = ServerSocket(0, 1, loopback).use { route(address, port, it.localPort) }
    override fun endpoint(address: String, port: Int): InetSocketAddress {
        dialed += address to port
        return InetSocketAddress(loopback, synchronized(routes) { routes[address to port] } ?: error("unexpected dial $address:$port"))
    }
    override fun source(peer: InetAddress): String = ADDRESS

    companion object { const val ADDRESS = "192.168.0.20" }
}

/**
 * The parts of a Mac host that a viewer talks to, over real TLS 1.2+ sockets on loopback:
 * the media port and the trusted port, and for a number the plain enrollment port and UDP
 * discovery. It checks what it reads as strictly as a host does.
 */
internal class LoopbackHost(private val identity: TestIdentity, private val dialer: LoopbackDialer, private val address: String = LoopbackDialer.ADDRESS) : Closeable {
    class Device(val name: String, val key: ByteArray)
    /** One viewer on the media port, and everything it sent. */
    class Viewer(val socket: SSLSocket, val hello: JsonObject) {
        val received = CopyOnWriteArrayList<Packet>()
        @Volatile var isGone = false
        val input: List<Packet> get() = received.filter { it.kind != PacketKind.HEARTBEAT }
        fun send(kind: PacketKind, payload: ByteArray = ByteArray(0)) = socket.outputStream.run { write(Packet(kind, payload).encoded()); flush() }
        fun picture(sequence: Long, isKeyframe: Boolean) {
            val unit = if (isKeyframe) KEYFRAME else DELTA
            send(PacketKind.VIDEO, ByteBuffer.allocate(17 + unit.size).putLong(sequence).putLong(sequence).put(if (isKeyframe) 1 else 0).put(unit).array())
        }
    }

    val devices = HashMap<String, Device>()
    val viewers = CopyOnWriteArrayList<Viewer>()
    val trustedOperations = CopyOnWriteArrayList<String>()
    val refusedHandshakes = CopyOnWriteArrayList<IOException>()
    @Volatile var isLocked = false
    @Volatile var sendsPictures = true
    private val tokens = HashSet<String>()
    private var issued = 100
    private val open = CopyOnWriteArrayList<Closeable>()

    init {
        serve(MEDIA_PORT, tls()) { media(secured(it)) }
        serve(TrustedReconnectClient.PORT, tls()) { trusted(secured(it)) }
    }

    fun invitation(): String = synchronized(tokens) {
        token(issued++).also(tokens::add).let { invitationText(address, MEDIA_PORT, identity.pin, it) }
    }
    fun saved(addresses: List<String> = listOf(address)) = SavedHost(token(1), "Synthetic Mac", addresses, identity.pin, token(2)).also(::trust)
    fun trust(host: SavedHost) = synchronized(devices) { devices[host.id] = Device("Phone", Invitation.decodeBase64Url(host.secret)) }
    override fun close() = open.forEach { it.close() }

    private fun tls() = identity.context.serverSocketFactory.createServerSocket(0, 8, loopback)
    private fun secured(socket: Socket) = (socket as SSLSocket).also {
        try { it.startHandshake() } catch (error: IOException) { refusedHandshakes += error; throw error }
        check(it.session.protocol in setOf("TLSv1.2", "TLSv1.3")) { it.session.protocol }
    }
    private fun serve(port: Int, server: ServerSocket, body: (Socket) -> Unit) {
        open += server
        dialer.route(address, port, server.localPort)
        background("host-$port") { while (true) { val socket = server.accept(); open += socket; background("host-peer") { socket.use(body) } } }
    }

    private fun media(socket: SSLSocket) {
        val input = DataInputStream(socket.inputStream)
        val hello = StrictJson.parse(read(input, PacketKind.HELLO).payload,
            setOf("v", "token", "name", "filesVersion", "videoControlVersion", "capabilitiesVersion"), 4096)
        val viewer = Viewer(socket, hello)
        if (synchronized(tokens) { !tokens.remove(hello.string("token")) }) return viewer.send(PacketKind.ERROR, """{"code":"auth"}""".toByteArray())
        viewers += viewer
        viewer.send(PacketKind.READY, readyJson(macCapabilities + ""","trustedVersion":1"""))
        if (sendsPictures) { viewer.picture(1, true); viewer.picture(2, false) }
        try { while (true) viewer.received += read(input) } finally { viewer.isGone = true }
    }

    private fun trusted(socket: SSLSocket) {
        val input = DataInputStream(socket.inputStream); val output = socket.outputStream
        fun answer(fields: Map<String, Any>, kind: PacketKind = PacketKind.HELLO) { output.write(Packet(kind, StrictJson.encode(fields)).encoded()); output.flush() }
        val request = StrictJson.parse(read(input, PacketKind.HELLO).payload, setOf("op", "id", "name", "value", "key"), 4096)
        val operation = request.string("op"); val id = request.string("id")
        trustedOperations += operation
        if (isLocked) return answer(mapOf("code" to "busy"), PacketKind.ERROR)
        if (operation == "register") {
            val isOnScreen = viewers.any { !it.isGone && it.hello.string("token") == request.string("value") }
            if (!isOnScreen) return answer(mapOf("code" to "rejected"), PacketKind.ERROR)
            synchronized(devices) { devices[id] = Device(request.string("name"), Invitation.decodeBase64Url(request.string("key"))) }
            return answer(mapOf("ok" to true))
        }
        val nonce = token(issued + 50); val device = synchronized(devices) { devices[id] }
        answer(mapOf("nonce" to nonce))
        val proof = StrictJson.parse(read(input, PacketKind.HELLO).payload, setOf("proof"), 4096).string("proof")
        val expected = device?.let { TrustedReconnectClient.proof(operation, id, nonce, it.name, identity.pin, it.key) }
        if (expected == null || proof != Invitation.encodeBase64Url(expected)) return answer(mapOf("code" to "rejected"), PacketKind.ERROR)
        if (operation == "connect") return answer(mapOf("invitation" to invitation()))
        synchronized(devices) { devices.remove(id) }
        answer(mapOf("ok" to true))
    }

    private fun read(input: DataInputStream, expected: PacketKind? = null): Packet {
        val kind = PacketKind.of(input.readByte()) ?: error("unknown packet"); val size = input.readInt()
        check(size in 0..4096 && (expected == null || kind == expected)) { "$kind $size" }
        return Packet(kind, ByteArray(size).also(input::readFully))
    }

    /** Shows [code]: answers discovery over UDP and one exchange over TCP, with [FakePairing] in place of SPAKE2. */
    fun showNumber(code: String) {
        val slot = ByteArray(16) { 9 }; val slotText = Invitation.encodeBase64Url(slot)
        val discovery = DatagramSocket(0, loopback).also(open::add)
        dialer.route(address, EnrollmentWire.DISCOVERY_PORT, discovery.localPort)
        background("host-discovery") {
            while (true) {
                val question = DatagramPacket(ByteArray(64), 64).also(discovery::receive)
                check(question.length == 24 && question.data.copyOf(8).contentEquals(EnrollmentWire.discoveryPrefix))
                val nonce = Invitation.encodeBase64Url(question.data.copyOfRange(8, 24))
                val reply = StrictJson.encode(mapOf("v" to 2, "nonce" to nonce, "slot" to slotText, "name" to "Nearby Mac", "port" to EnrollmentWire.ENROLLMENT_PORT))
                discovery.send(DatagramPacket(reply, reply.size, question.socketAddress))
            }
        }
        serve(EnrollmentWire.ENROLLMENT_PORT, ServerSocket(0, 8, loopback)) { socket ->
            val input = DataInputStream(socket.getInputStream()); val output = socket.getOutputStream()
            fun receive(kind: EnrollmentFrame.Kind): ByteArray {
                val (found, size) = EnrollmentFrame.header(ByteArray(5).also(input::readFully))
                check(found == kind)
                return ByteArray(size).also(input::readFully)
            }
            check(ByteArray(8).also(input::readFully).contentEquals(EnrollmentWire.preamble))
            val hello = receive(EnrollmentFrame.Kind.CLIENT_HELLO)
            check(hello.copyOf(16).contentEquals(slot))
            val crypto = FakePairing(code.toByteArray())
            crypto.process(hello.copyOfRange(16, 48))
            output.write(EnrollmentFrame(EnrollmentFrame.Kind.SERVER_HELLO, slot + crypto.message).encoded())
            val isSame = try { crypto.open(3, receive(EnrollmentFrame.Kind.CLIENT_CONFIRM)); true } catch (_: NativeException) { false }
            val answer = if (!isSame) EnrollmentFrame(EnrollmentFrame.Kind.ERROR, """{"code":"auth"}""".toByteArray()) else {
                val offer = mapOf("v" to 2, "slot" to slotText, "grant" to slotText, "invitation" to invitation(), "ttlMs" to 30_000)
                EnrollmentFrame(EnrollmentFrame.Kind.SERVER_OFFER, crypto.seal(4, StrictJson.encode(offer)))
            }
            output.write(answer.encoded())
        }
    }

    companion object {
        const val MEDIA_PORT = 48631
        val KEYFRAME = byteArrayOf(0, 0, 0, 1, 0x67, 1, 0, 0, 0, 1, 0x68, 2, 0, 0, 0, 1, 0x65, 3, 4)
        val DELTA = byteArrayOf(0, 0, 0, 1, 0x41, 5, 6)
    }
}

/** Has the sizes of the real thing and notices another number. Real SPAKE2 is tested in `:pairing-jni`. */
internal class FakePairing(private val password: ByteArray) : PairingSession {
    private val code = password.copyOf()
    @Volatile var isClosed = false
    override val message: ByteArray get() = ByteArray(32) { 1 }
    override fun process(peer: ByteArray) = demand(peer.size == 32, NativeFailure.MALFORMED)
    override fun seal(kind: Int, plaintext: ByteArray): ByteArray = ByteArray(20) { kind.toByte() } + code + plaintext
    override fun open(kind: Int, sealed: ByteArray): ByteArray {
        demand(sealed.copyOf(28).contentEquals(ByteArray(20) { kind.toByte() } + code), NativeFailure.TRUST)
        return sealed.copyOfRange(28, sealed.size)
    }
    override fun close() { code.fill(0); isClosed = true }
}
