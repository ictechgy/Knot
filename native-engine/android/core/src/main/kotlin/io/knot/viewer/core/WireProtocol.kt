// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.Base64

/** Kotlin counterpart of `Wire.swift`, `Invitation.swift`, `H264.swift` and `ViewerProtocol.cs`. */
enum class PacketKind(val code: Int) {
    HELLO(1), READY(2), VIDEO(3), HOST_HEARTBEAT(4),
    KEY(0x20), TEXT(0x21), POINTER(0x22), WHEEL(0x23), RELEASE_ALL(0x24), HEARTBEAT(0x25),
    CLIPBOARD_RESPONSE(0x31), QUALITY_STATUS(0x34), VIDEO_CONTROL(0x35), VIDEO_CONTROL_STATUS(0x36), ERROR(0x7f);

    companion object {
        fun of(code: Byte): PacketKind? = entries.firstOrNull { it.code == code.toInt() and 0xff }
    }
}

class Packet(val kind: PacketKind, val payload: ByteArray = ByteArray(0)) {
    val wireByteCount: Int get() = HEADER_BYTES + payload.size
    fun encoded(): ByteArray =
        ByteBuffer.allocate(wireByteCount).put(kind.code.toByte()).putInt(payload.size).put(payload).array()

    override fun equals(other: Any?) = other is Packet && kind == other.kind && payload.contentEquals(other.payload)
    override fun hashCode() = 31 * kind.hashCode() + payload.contentHashCode()
    override fun toString() = "Packet($kind, ${payload.size} bytes)"

    class Header(val kind: PacketKind, val size: Int)

    companion object {
        const val HEADER_BYTES = 5

        /** Bounds a host's packet before anything is allocated for it. */
        fun serverHeader(bytes: ByteArray): Header {
            demand(bytes.size == HEADER_BYTES, NativeFailure.MALFORMED)
            val kind = PacketKind.of(bytes[0]) ?: fail(NativeFailure.MALFORMED)
            val size = ByteBuffer.wrap(bytes).getInt(1)
            when (kind) {
                PacketKind.READY -> demand(size in 1..Ready.MAXIMUM_BYTES, NativeFailure.OVERSIZED)
                PacketKind.VIDEO -> demand(size in VideoPacket.SIZES, NativeFailure.OVERSIZED)
                PacketKind.HOST_HEARTBEAT -> demand(size == 0, NativeFailure.MALFORMED)
                PacketKind.QUALITY_STATUS -> demand(size == 9, NativeFailure.MALFORMED)
                PacketKind.VIDEO_CONTROL_STATUS -> demand(size == VideoControlStatus.BYTES, NativeFailure.MALFORMED)
                PacketKind.CLIPBOARD_RESPONSE -> demand(size in 18..1_048_576 + 18, NativeFailure.OVERSIZED)
                PacketKind.ERROR -> demand(size in 1..128, NativeFailure.OVERSIZED)
                else -> fail(NativeFailure.MALFORMED)
            }
            return Header(kind, size)
        }
    }
}

/** A host's one-use way in. It holds a token, so it never prints itself. */
class Invitation private constructor(val address: String, val port: Int, val certificateSha256: String, val token: String) {
    /** Grouped the way the Mac host shows it. */
    val fingerprint: String get() = certificateSha256.take(16).uppercase().chunked(4).joinToString(" ")

    fun hello(name: String, videoControlVersion: Int = 0, capabilitiesVersion: Int = 0): Packet {
        demand(isValidLabel(name), NativeFailure.MALFORMED)
        demand(videoControlVersion in 0..1 && capabilitiesVersion in 0..HostCapabilities.WIRE_VERSION, NativeFailure.UNSUPPORTED)
        val fields = mutableMapOf<String, Any>("v" to 1, "token" to token, "name" to name, "filesVersion" to 2)
        if (videoControlVersion == 1) fields["videoControlVersion"] = 1
        if (capabilitiesVersion == 1) fields["capabilitiesVersion"] = 1
        return Packet(PacketKind.HELLO, StrictJson.encode(fields))
    }

    companion object {
        private const val PREFIX = "knot-native:v1:"
        private val keys = setOf("v", "address", "port", "certificateSHA256", "token")

        fun parse(text: String): Invitation {
            demand(text.length <= 2048 && text.startsWith(PREFIX), NativeFailure.MALFORMED)
            val json = StrictJson.parse(decodeBase64Url(text.substring(PREFIX.length)), keys, 1536)
            demand(json.integer("v") == 1L, NativeFailure.UNSUPPORTED)
            val address = json.string("address"); val pin = json.string("certificateSHA256"); val token = json.string("token")
            demand(isPrivateIpv4(address) && isFingerprint(pin) && isToken(token), NativeFailure.MALFORMED)
            return Invitation(address, json.integer("port", 1..65535), pin, token)
        }

        /** 32 random bytes in the one unpadded base64url spelling they have. */
        fun isToken(text: String): Boolean =
            text.length == 43 && try { decodeBase64Url(text).size == 32 } catch (_: NativeException) { false }

        fun isFingerprint(text: String): Boolean = text.length == 64 && text.all { it in '0'..'9' || it in 'a'..'f' }

        fun fingerprintOf(certificate: ByteArray): String =
            MessageDigest.getInstance("SHA-256").digest(certificate).joinToString("") { "%02x".format(it) }

        fun decodeBase64Url(text: String): ByteArray {
            val bytes = try { Base64.getUrlDecoder().decode(text) } catch (_: IllegalArgumentException) { fail(NativeFailure.MALFORMED) }
            // Padding and stray trailing bits decode too, but are another spelling of the same bytes.
            demand(bytes.isNotEmpty() && encodeBase64Url(bytes) == text, NativeFailure.MALFORMED)
            return bytes
        }

        fun encodeBase64Url(bytes: ByteArray): String = Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)

        /** RFC 1918 or Tailscale's 100.64.0.0/10, in plain dotted decimal. */
        fun isPrivateIpv4(text: String): Boolean {
            val parts = text.split('.')
            if (parts.size != 4) return false
            val bytes = parts.map { part ->
                part.takeIf { it.length in 1..3 && it.all { digit -> digit in '0'..'9' } }?.toInt()
                    ?.takeIf { it <= 255 && it.toString() == part } ?: return false
            }
            return bytes[0] == 10 || (bytes[0] == 172 && bytes[1] in 16..31) ||
                (bytes[0] == 192 && bytes[1] == 168) || (bytes[0] == 100 && bytes[1] in 64..127)
        }

        fun isValidLabel(name: String): Boolean = name.toByteArray().size in 1..64 && name.codePoints().allMatch {
            when (Character.getType(it).toByte()) {
                Character.CONTROL, Character.FORMAT, Character.LINE_SEPARATOR, Character.PARAGRAPH_SEPARATOR, Character.SURROGATE -> false
                else -> true
            }
        }
    }
}

enum class HostOs(val wire: String) { WINDOWS("windows"), MACOS("macos") }
enum class HostVideoCodec(val wire: String) { H264("h264"), HEVC("hevc") }
enum class HostPointerMode(val wire: String) { ABSOLUTE("absolute"), RELATIVE("relative"), TOUCH("touch") }

/** What a host says about itself when the viewer offered `capabilitiesVersion: 1`. */
data class HostCapabilities(val version: Int, val hostOs: HostOs, val codecs: List<HostVideoCodec>, val pointerModes: List<HostPointerMode>) {
    companion object {
        const val WIRE_VERSION = 1
        val wireKeys = setOf("capabilitiesVersion", "hostOS", "hostCodecs", "pointerModes")

        internal fun of(json: JsonObject): HostCapabilities {
            demand(json.integer("capabilitiesVersion") == WIRE_VERSION.toLong(), NativeFailure.UNSUPPORTED)
            val os = json.string("hostOS")
            return HostCapabilities(
                WIRE_VERSION, HostOs.entries.firstOrNull { it.wire == os } ?: fail(NativeFailure.MALFORMED),
                tokens(json.string("hostCodecs")) { name -> HostVideoCodec.entries.firstOrNull { it.wire == name } },
                tokens(json.string("pointerModes")) { name -> HostPointerMode.entries.firstOrNull { it.wire == name } },
            )
        }

        private fun <T : Any> tokens(raw: String, find: (String) -> T?): List<T> {
            demand(raw.length in 1..64, NativeFailure.MALFORMED)
            val values = raw.split(',').map { find(it) ?: fail(NativeFailure.MALFORMED) }
            demand(values.toSet().size == values.size, NativeFailure.MALFORMED)
            return values
        }
    }
}

/** The host allowed this viewer. Files and clipboard are checked, but this viewer uses neither. */
class Ready private constructor(
    val video: VideoConfiguration, val qualityVersion: Int, val trustedVersion: Int, val videoControlVersion: Int,
    val capabilities: HostCapabilities?,
) {
    val capabilitiesVersion: Int get() = capabilities?.version ?: 0

    companion object {
        const val MAXIMUM_BYTES = 4096
        private val base = setOf("v", "codec", "width", "height", "fps", "bitrate", "hardwareEncoder")
        private val fileKeys = setOf("filesVersion", "filePort", "fileToken", "fileRootName")
        private val extensions = setOf("clipboardVersion", "qualityVersion", "trustedVersion", "videoControlVersion")

        fun parse(bytes: ByteArray): Ready {
            val json = StrictJson.parse(bytes, base, fileKeys + extensions + HostCapabilities.wireKeys, MAXIMUM_BYTES)
            if (hasGroup(json, fileKeys)) {
                demand(json.integer("filesVersion") == 2L, NativeFailure.UNSUPPORTED)
                demand(json.integer("filePort") == 48634L && Invitation.isToken(json.string("fileToken")) &&
                    Invitation.isValidLabel(json.string("fileRootName")), NativeFailure.MALFORMED)
            }
            val capabilities = if (hasGroup(json, HostCapabilities.wireKeys)) HostCapabilities.of(json) else null
            fun version(key: String): Int {
                if (key !in json) return 0
                demand(json.integer(key) == 1L, NativeFailure.UNSUPPORTED)
                return 1
            }
            version("clipboardVersion")
            val quality = version("qualityVersion"); val videoControl = version("videoControlVersion")
            demand(videoControl == 0 || quality == 1, NativeFailure.MALFORMED)
            val video = VideoConfiguration(json.integer("width", 0..VideoConfiguration.MAXIMUM_WIDTH),
                json.integer("height", 0..VideoConfiguration.MAXIMUM_HEIGHT), json.integer("fps", 1..60), json.integer("bitrate", VideoConfiguration.BITRATES))
            demand(json.integer("v") == 1L && json.string("codec") == "h264-annexb" && json.boolean("hardwareEncoder") && video.isValid,
                NativeFailure.MALFORMED)
            return Ready(video, quality, version("trustedVersion"), videoControl, capabilities)
        }

        /** All of the keys or none of them. */
        private fun hasGroup(json: JsonObject, keys: Set<String>): Boolean {
            val present = keys.count { it in json }
            demand(present == 0 || present == keys.size, NativeFailure.MALFORMED)
            return present > 0
        }
    }
}

/** One Annex-B access unit, still inside the packet it came in. Only parameter sets are copied. */
class AccessUnit internal constructor(
    val buffer: ByteArray, val offset: Int, val length: Int, val nals: List<Nal>,
) {
    class Nal(val type: Int, val offset: Int, val size: Int)

    val isIdr: Boolean = nals.any { it.type == 5 }
    val sps: List<ByteArray> = nals.filter { it.type == 7 }.map(::bytes)
    val pps: List<ByteArray> = nals.filter { it.type == 8 }.map(::bytes)
    fun bytes(nal: Nal): ByteArray = buffer.copyOfRange(nal.offset, nal.offset + nal.size)
}

object AnnexBParser {
    const val MAXIMUM_BYTES = 4_194_287

    fun parse(buffer: ByteArray, offset: Int = 0): AccessUnit {
        val length = buffer.size - offset
        demand(length in 1..MAXIMUM_BYTES, NativeFailure.OVERSIZED)
        val nals = ArrayList<AccessUnit.Nal>()
        var cursor = offset
        while (cursor < buffer.size) {
            val prefix = startCode(buffer, cursor)
            demand(prefix > 0, NativeFailure.MALFORMED)
            val begin = cursor + prefix
            cursor = begin
            while (cursor < buffer.size && startCode(buffer, cursor) == 0) cursor++
            var end = cursor
            while (end > begin && buffer[end - 1] == ZERO) end-- // Annex B permits trailing zero bytes.
            demand(end > begin && nals.size < 128 && buffer[begin] >= 0, NativeFailure.MALFORMED)
            val nal = AccessUnit.Nal(buffer[begin].toInt() and 31, begin, end - begin)
            demand(nal.type in 1..23, NativeFailure.MALFORMED)
            if (nal.type == 7 || nal.type == 8) {
                demand(nal.size <= 65_536 && nals.count { it.type == nal.type } < 8, NativeFailure.OVERSIZED)
            }
            nals += nal
        }
        demand(nals.any { it.type == 1 || it.type == 5 }, NativeFailure.MALFORMED)
        return AccessUnit(buffer, offset, length, nals)
    }

    private const val ZERO: Byte = 0
    private const val ONE: Byte = 1

    private fun startCode(bytes: ByteArray, at: Int): Int = when {
        at + 3 > bytes.size || bytes[at] != ZERO || bytes[at + 1] != ZERO -> 0
        bytes[at + 2] == ONE -> 3
        bytes[at + 2] == ZERO && at + 4 <= bytes.size && bytes[at + 3] == ONE -> 4
        else -> 0
    }
}

class VideoPacket private constructor(val sequence: ULong, val captureMicroseconds: ULong, val accessUnit: AccessUnit) {
    companion object {
        const val HEADER_BYTES = 17
        val SIZES = HEADER_BYTES + 1..4_194_304

        fun parse(payload: ByteArray, after: ULong): VideoPacket {
            demand(payload.size in SIZES, NativeFailure.OVERSIZED)
            val header = ByteBuffer.wrap(payload)
            val sequence = header.getLong(0).toULong(); val flags = payload[16].toInt()
            demand(sequence > after && (after != 0uL || sequence == 1uL) && flags in 0..1, NativeFailure.MALFORMED)
            val unit = AnnexBParser.parse(payload, HEADER_BYTES)
            demand(unit.isIdr == (flags == 1), NativeFailure.MALFORMED)
            return VideoPacket(sequence, header.getLong(8).toULong(), unit)
        }
    }
}

/** Order and contents of everything a host sends. The first refusal is final for the session. */
class ReceiveState(private val videoControlVersion: Int = 0, private val capabilitiesVersion: Int = 0) {
    var ready: Ready? = null
        private set
    var sequence: ULong = 0uL
        private set
    val videoControl = VideoControlReceiveState()
    private var hasFailed = false

    /** The writer registers a request here right before it sends it. */
    @Synchronized fun expect(request: VideoControlRequest) {
        demand(!hasFailed && ready?.videoControlVersion == 1, NativeFailure.STATE)
        videoControl.expect(request)
    }

    /** Returns the picture when the packet carried one. */
    @Synchronized fun accept(packet: Packet): VideoPacket? {
        demand(!hasFailed, NativeFailure.STATE)
        hasFailed = true
        val video = read(packet)
        hasFailed = false
        return video
    }

    private fun read(packet: Packet): VideoPacket? {
        val payload = packet.payload
        when (packet.kind) {
            PacketKind.READY -> {
                demand(ready == null, NativeFailure.STATE)
                val offer = Ready.parse(payload)
                val wasOffered = offer.videoControlVersion <= videoControlVersion && offer.capabilitiesVersion <= capabilitiesVersion
                demand(wasOffered, NativeFailure.STATE)
                ready = offer
                videoControl.start(offer.video)
            }
            PacketKind.VIDEO -> {
                demand(ready != null, NativeFailure.STATE)
                val video = VideoPacket.parse(payload, sequence)
                videoControl.acceptVideo(video)
                sequence = video.sequence
                return video
            }
            PacketKind.VIDEO_CONTROL_STATUS -> {
                demand(ready?.videoControlVersion == 1, NativeFailure.STATE)
                videoControl.accept(VideoControlStatus.parse(payload), sequence)
            }
            PacketKind.HOST_HEARTBEAT -> demand(payload.isEmpty(), NativeFailure.MALFORMED)
            PacketKind.QUALITY_STATUS -> {
                demand(ready?.qualityVersion == 1, NativeFailure.MALFORMED)
                val quality = QualityStatus.parse(payload)
                videoControl.acceptQuality(quality.fps, quality.bitrate)
            }
            PacketKind.ERROR -> hostError(payload)
            else -> fail(NativeFailure.STATE) // Also a clipboard answer: this viewer never asks for one.
        }
        return null
    }

    companion object {
        val hostErrorCodes = setOf("auth", "expired", "declined", "busy", "capture", "encoder", "input", "protocol", "timeout", "closed")

        fun hostError(payload: ByteArray): String {
            val code = StrictJson.parse(payload, setOf("code"), 128).string("code")
            demand(code in hostErrorCodes, NativeFailure.MALFORMED)
            return code
        }
    }
}
