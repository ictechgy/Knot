// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.core

import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction

sealed interface JsonValue {
    data class Text(val value: String) : JsonValue
    data class Integer(val value: Long) : JsonValue
    data class Bool(val value: Boolean) : JsonValue
}

/** One parsed object. A missing key and a value of another type are both malformed. */
class JsonObject internal constructor(private val values: Map<String, JsonValue>) {
    val keys: Set<String> get() = values.keys
    operator fun contains(key: String): Boolean = key in values
    fun string(key: String): String = (values[key] as? JsonValue.Text)?.value ?: fail(NativeFailure.MALFORMED)
    fun integer(key: String): Long = (values[key] as? JsonValue.Integer)?.value ?: fail(NativeFailure.MALFORMED)
    fun boolean(key: String): Boolean = (values[key] as? JsonValue.Bool)?.value ?: fail(NativeFailure.MALFORMED)
    fun integer(key: String, range: IntRange): Int {
        val value = integer(key)
        demand(value >= range.first && value <= range.last, NativeFailure.MALFORMED)
        return value.toInt()
    }
}

/**
 * Small schema-oriented parser, the counterpart of `StrictJSON.swift`: rejects duplicate
 * keys (including escaped aliases), non-integral numbers, nested containers, unknown
 * value kinds and trailing bytes.
 */
object StrictJson {
    fun parse(bytes: ByteArray, keys: Set<String>, limit: Int): JsonObject = parse(bytes, keys, emptySet(), limit)

    fun parse(bytes: ByteArray, required: Set<String>, optional: Set<String>, limit: Int): JsonObject {
        demand(bytes.isNotEmpty() && bytes.size <= limit, NativeFailure.MALFORMED)
        val result = Parser(decodeUtf8(bytes) ?: fail(NativeFailure.MALFORMED)).document()
        val isComplete = result.keys.containsAll(required) && result.keys.all { it in required || it in optional }
        demand(isComplete, NativeFailure.MALFORMED)
        return JsonObject(result)
    }

    /** Null for anything that is not well-formed UTF-8. Nothing is replaced. */
    fun decodeUtf8(bytes: ByteArray): String? = try {
        Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(bytes)).toString()
    } catch (_: CharacterCodingException) {
        null
    }

    /** Writes strings, integers and booleans, with the keys in order. */
    fun encode(fields: Map<String, Any>): ByteArray = fields.toSortedMap().entries.joinToString(",", "{", "}") { (key, value) ->
        quoted(key) + ":" + when (value) {
            is String -> quoted(value)
            is Int, is Long, is Boolean -> value.toString()
            else -> throw IllegalArgumentException("unsupported JSON value for $key")
        }
    }.toByteArray()

    private fun quoted(text: String): String = buildString {
        append('"')
        for (char in text) when {
            char == '"' || char == '\\' -> append('\\').append(char)
            char < ' ' -> append("\\u%04x".format(char.code))
            else -> append(char)
        }
        append('"')
    }

    private class Parser(private val text: String) {
        private var position = 0

        fun document(): Map<String, JsonValue> {
            val result = LinkedHashMap<String, JsonValue>()
            take('{')
            if (peek() == '}') position++ else while (true) {
                val key = string()
                demand(key !in result, NativeFailure.MALFORMED)
                take(':')
                result[key] = value()
                if (peek() == '}') { position++; break }
                take(',')
            }
            demand(peek() == null, NativeFailure.MALFORMED)
            return result
        }

        /** The next character that is not whitespace, without consuming it. */
        private fun peek(): Char? {
            while (position < text.length && text[position] in "\t\n\r ") position++
            return text.getOrNull(position)
        }

        private fun take(expected: Char) {
            demand(peek() == expected, NativeFailure.MALFORMED)
            position++
        }

        private fun next(): Char = text.getOrNull(position++) ?: fail(NativeFailure.MALFORMED)

        private fun value(): JsonValue {
            if (peek() == '"') return JsonValue.Text(string())
            for ((literal, value) in listOf("true" to true, "false" to false)) {
                if (text.startsWith(literal, position)) { position += literal.length; return JsonValue.Bool(value) }
            }
            val start = position
            if (text.getOrNull(position) == '-') position++
            val first = position
            while (text.getOrNull(position).let { it != null && it in '0'..'9' }) {
                position++
                if (text[first] == '0') break // No leading zeros; whatever follows is refused by the caller.
            }
            demand(position > first, NativeFailure.MALFORMED)
            return JsonValue.Integer(text.substring(start, position).toLongOrNull() ?: fail(NativeFailure.MALFORMED))
        }

        private fun string(): String {
            take('"')
            val result = StringBuilder()
            while (true) {
                val char = next()
                when {
                    char == '"' -> break
                    char == '\\' -> result.append(escaped())
                    char < ' ' -> fail(NativeFailure.MALFORMED)
                    else -> result.append(char)
                }
            }
            // An escape may name half of a surrogate pair, which is not text.
            demand(Charsets.UTF_16BE.newEncoder().canEncode(result), NativeFailure.MALFORMED)
            return result.toString()
        }

        private fun escaped(): Char = when (val char = next()) {
            '"', '\\', '/' -> char
            'b' -> '\b'
            'f' -> '\u000c'
            'n' -> '\n'
            'r' -> '\r'
            't' -> '\t'
            'u' -> {
                var code = 0
                repeat(4) {
                    val digit = next()
                    demand(digit in '0'..'9' || digit in 'a'..'f' || digit in 'A'..'F', NativeFailure.MALFORMED)
                    code = code * 16 + digit.digitToInt(16)
                }
                code.toChar()
            }
            else -> fail(NativeFailure.MALFORMED)
        }
    }
}
