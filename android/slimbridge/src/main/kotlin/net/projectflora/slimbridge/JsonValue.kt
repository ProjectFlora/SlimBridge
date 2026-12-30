//
// A JSON value, as the bridge reads it from a message and writes it to one.
//

package net.projectflora.slimbridge

import java.math.BigDecimal
import java.util.Collections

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

    /** The JSON text, the same as [toJsonText]. */
    final override fun toString(): String = toJsonText()

    /** Parses JSON text into values. */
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

/**
 * `true` or `false`.
 *
 * @property value the boolean.
 */
public class JsonBool private constructor(public val value: Boolean) : JsonValue() {
    /** True when [other] is a [JsonBool] with the same value. */
    override fun equals(other: Any?): Boolean = other is JsonBool && other.value == value

    /** The hash code of [value]. */
    override fun hashCode(): Int = value.hashCode()

    /** The two JSON booleans, and a lookup between them. */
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

    /**
     * The number as an [Int], or `null` when it is not an integer in the [Int]
     * range. `1.0` and `1e0` are 1. It reads the text in linear time, with no
     * arbitrary-precision arithmetic, so a number with many digits from the
     * page costs no more than reading it.
     */
    public fun toIntOrNull(): Int? = exactLong()?.takeIf { it in Int.MIN_VALUE..Int.MAX_VALUE }?.toInt()

    /** The number as a [Long], or `null` when it is not an integer in the [Long] range. Linear time, like [toIntOrNull]. */
    public fun toLongOrNull(): Long? = exactLong()

    /** The number as a [Double], rounded to the nearest one (infinite when out of range). */
    public fun toDouble(): Double = text.toDouble()

    /**
     * The number as a [BigDecimal], exactly. Its cost grows faster than the
     * length of the text: bound the length before converting a number from
     * untrusted content.
     */
    public fun toBigDecimal(): BigDecimal = BigDecimal(text)

    /**
     * The exact integer value of [text], or `null` when it has a nonzero
     * fraction or does not fit in a [Long]. [text] is valid number text.
     */
    private fun exactLong(): Long? {
        var index = 0
        val negative = text[0] == '-'
        if (negative) index++
        val intStart = index
        while (index < text.length && text[index] in '0'..'9') index++
        val intEnd = index
        var fracStart = index
        var fracEnd = index
        if (index < text.length && text[index] == '.') {
            fracStart = ++index
            while (index < text.length && text[index] in '0'..'9') index++
            fracEnd = index
        }
        // The exponent, saturated: any value beyond ±10^9 decides the result alone.
        var exponent = 0L
        if (index < text.length) {
            index++ // e or E
            val expNegative = text[index] == '-'
            if (text[index] == '+' || text[index] == '-') index++
            while (index < text.length) {
                if (exponent < 1_000_000_000L) exponent = exponent * 10 + (text[index] - '0')
                index++
            }
            if (expNegative) exponent = -exponent
        }
        // The significant digits are the integer and fraction digits without
        // leading or trailing zeros; the value is digits * 10^scale.
        val digits = StringBuilder()
        for (i in intStart until intEnd) if (digits.isNotEmpty() || text[i] != '0') digits.append(text[i])
        val leadingZerosInFraction = if (digits.isEmpty()) {
            var zeros = 0
            while (fracStart + zeros < fracEnd && text[fracStart + zeros] == '0') zeros++
            zeros
        } else {
            0
        }
        for (i in fracStart + leadingZerosInFraction until fracEnd) digits.append(text[i])
        var scale = exponent - (fracEnd - fracStart)
        var end = digits.length
        while (end > 0 && digits[end - 1] == '0') {
            end--
            scale++
        }
        if (end == 0) return 0L // zero, with any exponent
        if (scale < 0) return null // a nonzero fraction
        if (end + scale > 19) return null // at least 10^19, beyond the Long range
        var value = 0L
        for (i in 0 until end) value = value * 10 + (digits[i] - '0')
        repeat(scale.toInt()) { value *= 10 }
        // Accumulated as a positive number of at most 19 digits: it may have
        // wrapped only when it is beyond Long.MAX_VALUE, except -2^63 itself.
        return when {
            value >= 0 -> if (negative) -value else value
            negative && value == Long.MIN_VALUE -> Long.MIN_VALUE
            else -> null
        }
    }

    /** True when [other] is a [JsonNumber] with the same text. */
    override fun equals(other: Any?): Boolean = other is JsonNumber && other.text == text

    /** The hash code of [text]. */
    override fun hashCode(): Int = text.hashCode()

    /** Creates a number from a Kotlin value. */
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

/**
 * A string.
 *
 * @property value the string's text.
 */
public class JsonString(public val value: String) : JsonValue() {
    /** True when [other] is a [JsonString] with the same text. */
    override fun equals(other: Any?): Boolean = other is JsonString && other.value == value

    /** The hash code of [value]. */
    override fun hashCode(): Int = value.hashCode()
}

/**
 * An array. It is a read-only [List] of its elements, and equal to any
 * [List] with equal elements in the same order, as the [List] contract says.
 */
public class JsonArray(elements: List<JsonValue>) :
    JsonValue(),
    // Unmodifiable: Java code could change a plain copy through its iterators and sublists.
    List<JsonValue> by Collections.unmodifiableList(elements.toList()) {
    public constructor(vararg elements: JsonValue) : this(elements.asList())

    /** True when [other] is a [List] with the same elements, in the same order. */
    override fun equals(other: Any?): Boolean =
        other is List<*> && size == other.size && indices.all { this[it] == other[it] }

    /** The hash code of the elements, in order. */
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
    // Unmodifiable: Java code could change a plain copy through its entries, keys, and values.
    Map<String, JsonValue> by Collections.unmodifiableMap(LinkedHashMap(members)) {
    public constructor(vararg members: Pair<String, JsonValue>) : this(linkedMapOf(*members))

    /** True when [other] is a [Map] with the same entries. */
    override fun equals(other: Any?): Boolean =
        other is Map<*, *> && size == other.size && entries.all { (name, value) -> other[name] == value }

    /** The hash code of the entries, in any order. */
    override fun hashCode(): Int = entries.sumOf { (name, value) -> name.hashCode() xor value.hashCode() }

    /** The constants for objects. */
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
        // Appends ASCII text, which is as many UTF-8 bytes as characters,
        // only when it fits in the budget.
        fun ascii(text: String): Boolean {
            if (bytes + text.length > maxBytes) return false
            output.append(text)
            bytes += text.length
            return true
        }
        fun string(text: String): Boolean {
            val written = writeString(text, output, maxBytes - bytes)
            if (written < 0) return false
            bytes += written
            return true
        }
        while (true) {
            val fits = when (val current = next) {
                null -> true
                is JsonNull -> ascii("null")
                is JsonBool -> ascii(if (current.value) "true" else "false")
                is JsonNumber -> ascii(current.text)
                is JsonString -> string(current.value)
                is JsonArray -> {
                    if (stack.size >= maxDepth) return Outcome.TOO_DEEP
                    stack.add(Frame(current.iterator(), isArray = true))
                    ascii("[")
                }
                is JsonObject -> {
                    if (stack.size >= maxDepth) return Outcome.TOO_DEEP
                    stack.add(Frame(current.entries.iterator(), isArray = false))
                    ascii("{")
                }
            }
            if (!fits) return Outcome.TOO_LARGE
            next = null
            val top = stack.lastOrNull() ?: return Outcome.WRITTEN
            if (!top.items.hasNext()) {
                stack.removeAt(stack.size - 1)
                if (!ascii(if (top.isArray) "]" else "}")) return Outcome.TOO_LARGE
                continue
            }
            if (top.started && !ascii(",")) return Outcome.TOO_LARGE
            top.started = true
            when (val item = top.items.next()) {
                is Map.Entry<*, *> -> {
                    if (!string(item.key as String) || !ascii(":")) return Outcome.TOO_LARGE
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

    /**
     * Writes [value] as a JSON string, escaping as `JSON.stringify` does, and
     * returns the number of UTF-8 bytes written. It stops as soon as the next
     * character would pass [maxBytes], and returns -1 then, leaving [output]
     * incomplete: the work is bounded by the budget, not by the string.
     */
    fun writeString(value: String, output: StringBuilder, maxBytes: Long = Long.MAX_VALUE): Long {
        if (maxBytes < 2) return -1
        output.append('"')
        var bytes = 1L
        // Room for the closing quote is kept at every step.
        val limit = maxBytes - 1
        var index = 0
        val length = value.length
        while (index < length) {
            val char = value[index]
            val added = when {
                char == '"' -> append("\\\"", output, bytes, limit)
                char == '\\' -> append("\\\\", output, bytes, limit)
                char == '\b' -> append("\\b", output, bytes, limit)
                char == '\u000C' -> append("\\f", output, bytes, limit)
                char == '\n' -> append("\\n", output, bytes, limit)
                char == '\r' -> append("\\r", output, bytes, limit)
                char == '\t' -> append("\\t", output, bytes, limit)
                char < ' ' -> append(escape(char), output, bytes, limit)
                char.isHighSurrogate() && index + 1 < length && value[index + 1].isLowSurrogate() -> {
                    if (bytes + 4 > limit) {
                        -1
                    } else {
                        output.append(char).append(value[index + 1])
                        index++
                        4
                    }
                }
                char.isSurrogate() -> append(escape(char), output, bytes, limit)
                else -> {
                    val size = if (char.code < 0x80) 1 else if (char.code < 0x800) 2 else 3
                    if (bytes + size > limit) {
                        -1
                    } else {
                        output.append(char)
                        size
                    }
                }
            }
            if (added < 0) return -1
            bytes += added
            index++
        }
        output.append('"')
        return bytes + 1
    }

    /** Appends the ASCII [text] if it fits under [limit], and returns its size, or -1. */
    private fun append(text: String, output: StringBuilder, bytes: Long, limit: Long): Int {
        if (bytes + text.length > limit) return -1
        output.append(text)
        return text.length
    }

    private fun escape(char: Char): String {
        val hex = char.code.toString(16)
        return "\\u" + "0".repeat(4 - hex.length) + hex
    }

    /** The JSON text of [value] as a quoted string. */
    fun quoted(value: String): String = StringBuilder(value.length + 2).also { writeString(value, it) }.toString()
}
