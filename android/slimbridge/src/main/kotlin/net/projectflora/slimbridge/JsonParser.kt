//
// A strict JSON parser (RFC 8259) for the messages of spec/protocol.md.
//

package net.projectflora.slimbridge

/** Why [JsonValue.parse] did not accept a text. */
public class JsonParseException internal constructor(
    /** What kind of problem it is. */
    public val reason: Reason,
    message: String,
) : Exception(message) {
    /** The kinds of problems. */
    public enum class Reason {
        /** The text is not valid JSON. */
        SYNTAX,

        /**
         * An object has two members with the same name (spec section 2). The
         * text is valid JSON, but readers would disagree on what it says.
         */
        DUPLICATE_MEMBER,

        /**
         * Arrays and objects nest deeper than 512 levels (spec section 10).
         * The text may be valid JSON; parsing stopped at the limit.
         */
        TOO_DEEP,
    }
}

/**
 * The parser behind [JsonValue.parse].
 *
 * - Member names are compared as Kotlin [String]s, that is by their UTF-16
 *   code units, lone surrogates included, as JavaScript compares them. Escaped
 *   and unescaped spellings of one name (`"a"` and `"a"`) are the same
 *   name.
 * - Lone surrogates, raw or escaped, are kept, as `JSON.parse` keeps them.
 * - It recurses once per level, and stops at [MAX_DEPTH] levels, so the stack
 *   it needs is bounded.
 */
internal class JsonParser private constructor(private val text: String) {
    private var index = 0
    private var depth = 0

    /** The first duplicate member name found, if any. */
    private var duplicate: String? = null

    companion object {
        /** The nesting limit: the minimum the protocol requires (spec section 10). */
        const val MAX_DEPTH = 512

        fun parse(text: String): JsonValue {
            val parser = JsonParser(text)
            parser.skipWhitespace()
            val value = parser.parseValue()
            parser.skipWhitespace()
            if (parser.index != text.length) throw parser.syntax("Unexpected text after the value")
            // Reported only once the whole text is known to be valid JSON, so
            // that invalid JSON is always a syntax error (spec section 11
            // checks "not valid JSON" first).
            parser.duplicate?.let { name ->
                throw JsonParseException(
                    JsonParseException.Reason.DUPLICATE_MEMBER,
                    "Duplicate member name: ${JsonWriter.quoted(name)}",
                )
            }
            return value
        }
    }

    private fun parseValue(): JsonValue {
        if (index >= text.length) throw syntax("Unexpected end of text")
        return when (val char = text[index]) {
            '{' -> parseObject()
            '[' -> parseArray()
            '"' -> JsonString(parseString())
            't' -> literal("true", JsonBool.TRUE)
            'f' -> literal("false", JsonBool.FALSE)
            'n' -> literal("null", JsonNull)
            else -> if (char == '-' || char in '0'..'9') parseNumber() else throw syntax("Unexpected character")
        }
    }

    private fun enter() {
        depth++
        if (depth > MAX_DEPTH) {
            throw JsonParseException(
                JsonParseException.Reason.TOO_DEEP,
                "Arrays and objects nest deeper than $MAX_DEPTH levels",
            )
        }
    }

    private fun parseObject(): JsonObject {
        enter()
        index++ // {
        val members = LinkedHashMap<String, JsonValue>()
        skipWhitespace()
        if (peek() == '}') {
            index++
            depth--
            return JsonObject(members)
        }
        while (true) {
            if (peek() != '"') throw syntax("Expected a member name")
            val name = parseString()
            skipWhitespace()
            if (peek() != ':') throw syntax("Expected ':'")
            index++
            skipWhitespace()
            val value = parseValue()
            if (members.containsKey(name)) {
                if (duplicate == null) duplicate = name
            } else {
                members[name] = value
            }
            skipWhitespace()
            when (peek()) {
                ',' -> {
                    index++
                    skipWhitespace()
                }
                '}' -> {
                    index++
                    depth--
                    return JsonObject(members)
                }
                else -> throw syntax("Expected ',' or '}'")
            }
        }
    }

    private fun parseArray(): JsonArray {
        enter()
        index++ // [
        val elements = ArrayList<JsonValue>()
        skipWhitespace()
        if (peek() == ']') {
            index++
            depth--
            return JsonArray(elements)
        }
        while (true) {
            elements.add(parseValue())
            skipWhitespace()
            when (peek()) {
                ',' -> {
                    index++
                    skipWhitespace()
                }
                ']' -> {
                    index++
                    depth--
                    return JsonArray(elements)
                }
                else -> throw syntax("Expected ',' or ']'")
            }
        }
    }

    private fun parseString(): String {
        index++ // "
        val output = StringBuilder()
        while (true) {
            if (index >= text.length) throw syntax("Unterminated string")
            val char = text[index++]
            when {
                char == '"' -> return output.toString()
                char == '\\' -> {
                    if (index >= text.length) throw syntax("Unterminated escape")
                    when (text[index++]) {
                        '"' -> output.append('"')
                        '\\' -> output.append('\\')
                        '/' -> output.append('/')
                        'b' -> output.append('\b')
                        'f' -> output.append('\u000C')
                        'n' -> output.append('\n')
                        'r' -> output.append('\r')
                        't' -> output.append('\t')
                        'u' -> output.append(parseHex4())
                        else -> throw syntax("Invalid escape")
                    }
                }
                char < ' ' -> throw syntax("Unescaped control character in a string")
                else -> output.append(char)
            }
        }
    }

    private fun parseHex4(): Char {
        if (index + 4 > text.length) throw syntax("Invalid \\u escape")
        var code = 0
        repeat(4) {
            val digit = Character.digit(text[index++], 16)
            // Character.digit also accepts non-ASCII digits; JSON allows only ASCII hex.
            if (digit < 0 || text[index - 1].code > 0x7F) throw syntax("Invalid \\u escape")
            code = code * 16 + digit
        }
        return code.toChar()
    }

    private fun parseNumber(): JsonNumber {
        val start = index
        if (peek() == '-') index++
        while (index < text.length && text[index].let { it in '0'..'9' || it == '.' || it == 'e' || it == 'E' || it == '+' || it == '-' }) {
            index++
        }
        val number = text.substring(start, index)
        if (!JsonNumber.isValidNumberText(number)) throw syntax("Invalid number")
        return JsonNumber(number)
    }

    private fun literal(word: String, value: JsonValue): JsonValue {
        if (!text.startsWith(word, index)) throw syntax("Invalid literal")
        index += word.length
        return value
    }

    private fun peek(): Char? = if (index < text.length) text[index] else null

    private fun skipWhitespace() {
        while (index < text.length) {
            when (text[index]) {
                ' ', '\t', '\n', '\r' -> index++
                else -> return
            }
        }
    }

    private fun syntax(message: String) =
        JsonParseException(JsonParseException.Reason.SYNTAX, "$message at offset $index")
}
