//
// A JSON value, as the bridge reads it from a message and writes it to one.
//

package net.projectflora.slimbridge

import java.math.BigDecimal

/**
 * A JSON value ([RFC 8259](https://www.rfc-editor.org/rfc/rfc8259)): the
 * `params` a handler receives, the result it returns, and the `data` of a
 * [BridgeError].
 *
 * - Numbers keep the exact text they were written with ([JsonNumber.text]),
 *   so that no precision is lost between the wire and the application.
 * - Strings and member names are Kotlin [String]s, compared by their UTF-16
 *   code units (lone surrogates included), as JSON text and JavaScript
 *   compare them.
 * - [JsonObject] keeps its members in insertion order (the order of the
 *   message, for a parsed object).
 *
 * [toString] returns the JSON text, the same as [toJsonText].
 */
public sealed class JsonValue {
    /**
     * The JSON text of this value, without insignificant whitespace.
     *
     * A lone surrogate in a string or member name is written as a `\uXXXX`
     * escape, as `JSON.stringify` writes it, so that the text stays valid
     * UTF-16 and the value reads back unchanged.
     */
    public fun toJsonText(): String {
        val output = StringBuilder()
        JsonWriter.write(this, output, maxDepth = Int.MAX_VALUE, maxBytes = Long.MAX_VALUE)
        return output.toString()
    }

    final override fun toString(): String = toJsonText()

    public companion object {
        /**
         * Parses JSON text strictly, the way the bridge reads messages: an
         * object with two members of the same name, at any depth, is an
         * error, and so is nesting deeper than 512 levels.
         *
         * @throws JsonParseException when the text is not accepted.
         */
        @JvmStatic
        public fun parse(text: String): JsonValue = JsonParser.parse(text)
    }
}

/** The JSON `null`. */
public data object JsonNull : JsonValue()

/** `true` or `false`. */
public class JsonBool private constructor(public val value: Boolean) : JsonValue() {
    override fun equals(other: Any?): Boolean = other is JsonBool && other.value == value

    override fun hashCode(): Int = value.hashCode()

    public companion object {
        /** The JSON `true`. */
        @JvmField public val TRUE: JsonBool = JsonBool(true)

        /** The JSON `false`. */
        @JvmField public val FALSE: JsonBool = JsonBool(false)

        /** [TRUE] or [FALSE]. */
        @JvmStatic
        public fun of(value: Boolean): JsonBool = if (value) TRUE else FALSE
    }
}

/**
 * A number, as its JSON text (for example `"42"`, `"-0.5"`, or `"1e3"`).
 *
 * Two numbers are equal when their texts are equal: `1` and `1.0` are
 * different values here, though they are the same number.
 *
 * @property text the number's JSON text.
 * @throws IllegalArgumentException when [text] is not a JSON number (RFC 8259
 *   section 6), so that every value can be written as JSON.
 */
public class JsonNumber(public val text: String) : JsonValue() {
    init {
        require(isValidNumberText(text)) { "Not a JSON number: $text" }
    }

    /** The number as an [Int], or `null` when it is not an integer in the [Int] range. `1.0` and `1e0` are 1. */
    public fun toIntOrNull(): Int? = exact { it.intValueExact() }

    /** The number as a [Long], or `null` when it is not an integer in the [Long] range. */
    public fun toLongOrNull(): Long? = exact { it.longValueExact() }

    /** The number as a [Double], rounded to the nearest one (infinite when out of range). */
    public fun toDouble(): Double = text.toDouble()

    /** The number as a [BigDecimal], exactly. */
    public fun toBigDecimal(): BigDecimal = BigDecimal(text)

    private inline fun <T> exact(convert: (BigDecimal) -> T): T? =
        try {
            convert(BigDecimal(text))
        } catch (_: ArithmeticException) {
            null
        } catch (_: NumberFormatException) {
            // An exponent outside the Int range.
            null
        }

    override fun equals(other: Any?): Boolean = other is JsonNumber && other.text == text

    override fun hashCode(): Int = text.hashCode()

    public companion object {
        /** The number [value]. */
        @JvmStatic
        public fun of(value: Int): JsonNumber = JsonNumber(value.toString())

        /** The number [value]. */
        @JvmStatic
        public fun of(value: Long): JsonNumber = JsonNumber(value.toString())

        /**
         * The number [value], written as Kotlin writes a [Double] (`0.5`,
         * `1.0E10`). An integral value within ±2^53 is written without a
         * fraction (`3`, not `3.0`).
         *
         * @throws IllegalArgumentException for NaN and the infinities, which JSON cannot write.
         */
        @JvmStatic
        public fun of(value: Double): JsonNumber {
            require(value.isFinite()) { "JSON has no number for $value" }
            if (value == Math.rint(value) && kotlin.math.abs(value) <= MAX_SAFE_INTEGER) {
                // -0.0 is written as 0, as JSON.stringify writes it.
                return JsonNumber(value.toLong().toString())
            }
            return JsonNumber(value.toString())
        }

        private const val MAX_SAFE_INTEGER = 9007199254740991.0

        /** Whether [text] is a JSON number: `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`. */
        internal fun isValidNumberText(text: String): Boolean {
            var index = 0
            val length = text.length
            fun digits(): Boolean {
                val start = index
                while (index < length && text[index] in '0'..'9') index++
                return index > start
            }
            if (index < length && text[index] == '-') index++
            if (index >= length) return false
            if (text[index] == '0') {
                index++
            } else if (text[index] in '1'..'9') {
                digits()
            } else {
                return false
            }
            if (index < length && text[index] == '.') {
                index++
                if (!digits()) return false
            }
            if (index < length && (text[index] == 'e' || text[index] == 'E')) {
                index++
                if (index < length && (text[index] == '+' || text[index] == '-')) index++
                if (!digits()) return false
            }
            return index == length
        }
    }
}

/** A string. */
public class JsonString(public val value: String) : JsonValue() {
    override fun equals(other: Any?): Boolean = other is JsonString && other.value == value

    override fun hashCode(): Int = value.hashCode()
}

/**
 * An array. It is a read-only [List] of its elements, and equal to any
 * [List] with equal elements in the same order, as the [List] contract says.
 */
public class JsonArray(elements: List<JsonValue>) : JsonValue(), List<JsonValue> by elements.toList() {
    public constructor(vararg elements: JsonValue) : this(elements.asList())

    override fun equals(other: Any?): Boolean =
        other is List<*> && size == other.size && indices.all { this[it] == other[it] }

    override fun hashCode(): Int = fold(1) { hash, element -> 31 * hash + element.hashCode() }
}

/**
 * An object. It is a read-only [Map] of its members, in insertion order.
 *
 * Two objects are equal when they have the same members, in any order. An
 * object is equal to any [Map] with the same entries, as the [Map] contract
 * says.
 */
public class JsonObject(members: Map<String, JsonValue>) :
    JsonValue(),
    Map<String, JsonValue> by LinkedHashMap(members) {
    public constructor(vararg members: Pair<String, JsonValue>) : this(linkedMapOf(*members))

    override fun equals(other: Any?): Boolean =
        other is Map<*, *> && size == other.size && entries.all { (name, value) -> other[name] == value }

    override fun hashCode(): Int = entries.sumOf { (name, value) -> name.hashCode() xor value.hashCode() }

    public companion object {
        /** The empty object, `{}`. */
        @JvmField public val EMPTY: JsonObject = JsonObject(emptyMap())
    }
}

/** Writes JSON text. */
internal object JsonWriter {
    /** How [write] ended. */
    enum class Outcome {
        /** The whole value was written. */
        WRITTEN,

        /** The nesting exceeded the depth limit; the output is incomplete. */
        TOO_DEEP,

        /** The text exceeded the byte limit; the output is incomplete. */
        TOO_LARGE,
    }

    /**
     * Writes [value] to [output] without recursion, so that a value nested
     * deeper than the thread's stack allows is still written.
     *
     * It stops, leaving [output] incomplete, as soon as the nesting exceeds
     * [maxDepth] (counting each array and object as one level, as spec
     * section 10 does), or as soon as what it wrote exceeds [maxBytes] in
     * UTF-8. The byte limit bounds the work for a value that is small in
     * memory but large as text, such as one array shared many times.
     */
    fun write(value: JsonValue, output: StringBuilder, maxDepth: Int, maxBytes: Long): Outcome {
        val stack = ArrayList<Frame>()
        var next: JsonValue? = value
        var bytes = 0L
        var counted = output.length
        while (true) {
            when (val current = next) {
                null -> {}
                is JsonNull -> output.append("null")
                is JsonBool -> output.append(if (current.value) "true" else "false")
                is JsonNumber -> output.append(current.text)
                is JsonString -> writeString(current.value, output)
                is JsonArray -> {
                    if (stack.size >= maxDepth) return Outcome.TOO_DEEP
                    output.append('[')
                    stack.add(Frame(current.iterator(), isArray = true))
                }
                is JsonObject -> {
                    if (stack.size >= maxDepth) return Outcome.TOO_DEEP
                    output.append('{')
                    stack.add(Frame(current.entries.iterator(), isArray = false))
                }
            }
            next = null
            // Each step appends whole strings, so no surrogate pair is split here.
            bytes += ProtocolRules.utf8Size(output, counted, output.length)
            counted = output.length
            if (bytes > maxBytes) return Outcome.TOO_LARGE
            val top = stack.lastOrNull() ?: return Outcome.WRITTEN
            if (!top.items.hasNext()) {
                stack.removeAt(stack.size - 1)
                output.append(if (top.isArray) ']' else '}')
                continue
            }
            if (top.started) output.append(',')
            top.started = true
            when (val item = top.items.next()) {
                is Map.Entry<*, *> -> {
                    writeString(item.key as String, output)
                    output.append(':')
                    next = item.value as JsonValue
                }
                else -> next = item as JsonValue
            }
        }
    }

    /** A container being written: what is left of it, and whether anything was written yet. */
    private class Frame(val items: Iterator<Any?>, val isArray: Boolean) {
        var started = false
    }

    /** Writes [value] as a JSON string, escaping as `JSON.stringify` does. */
    fun writeString(value: String, output: StringBuilder) {
        output.append('"')
        var index = 0
        val length = value.length
        while (index < length) {
            val char = value[index]
            when {
                char == '"' -> output.append("\\\"")
                char == '\\' -> output.append("\\\\")
                char == '\b' -> output.append("\\b")
                char == '\u000C' -> output.append("\\f")
                char == '\n' -> output.append("\\n")
                char == '\r' -> output.append("\\r")
                char == '\t' -> output.append("\\t")
                char < ' ' -> appendEscape(char, output)
                char.isHighSurrogate() && index + 1 < length && value[index + 1].isLowSurrogate() -> {
                    output.append(char).append(value[index + 1])
                    index++
                }
                char.isSurrogate() -> appendEscape(char, output)
                else -> output.append(char)
            }
            index++
        }
        output.append('"')
    }

    private fun appendEscape(char: Char, output: StringBuilder) {
        output.append("\\u")
        val hex = char.code.toString(16)
        repeat(4 - hex.length) { output.append('0') }
        output.append(hex)
    }

    /** The JSON text of [value] as a quoted string. */
    fun quoted(value: String): String = StringBuilder(value.length + 2).also { writeString(value, it) }.toString()
}
