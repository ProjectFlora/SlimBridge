//
// Protocol constants, the error object, and name and ID rules
// (spec/protocol.md).
//

package net.projectflora.slimbridge

/**
 * The error codes reserved by the protocol (spec section 9.2).
 *
 * Applications may use any code outside -32768..-32000; positive codes are
 * recommended.
 */
public object ErrorCode {
    /** The message is not valid JSON. Reported to the diagnostics hook only. */
    public const val PARSE_ERROR: Int = -32700

    /** The message is JSON but not a valid request. */
    public const val INVALID_MESSAGE: Int = -32600

    /** No method with this name is registered. */
    public const val METHOD_NOT_FOUND: Int = -32601

    /** `params` is not an object, or the method rejected the parameters. */
    public const val INVALID_PARAMS: Int = -32602

    /** The handler failed. */
    public const val INTERNAL_ERROR: Int = -32603

    /** The origin of the web content may not use this method's module. */
    public const val ORIGIN_NOT_ALLOWED: Int = -32000

    /** No response arrived within the caller's timeout (local only). */
    public const val TIMEOUT: Int = -32001

    /** The caller cancelled the request (local only). */
    public const val CANCELLED: Int = -32002

    /** A message exceeded the size limit or the depth limit. */
    public const val MESSAGE_TOO_LARGE: Int = -32003

    /** The handshake has not completed. */
    public const val NOT_CONNECTED: Int = -32004

    /** The two sides have no protocol version in common. */
    public const val UNSUPPORTED_PROTOCOL_VERSION: Int = -32005
}

/**
 * An error object (spec section 9.1), sent to the web content as the `error`
 * of a response.
 *
 * Throw it from a handler to answer with this error. [message] and [data]
 * reach the web content, so they must not contain secrets.
 *
 * @property code what went wrong. Use a code outside -32768..-32000
 *   (positive codes are recommended) unless the error is one the protocol
 *   defines.
 * @property message a short description for logs. Programs must not parse it.
 * @property data extra information, or `null` for no `data` member
 *   ([JsonNull] sends an explicit `null`).
 */
public class BridgeError(
    public val code: Int,
    override val message: String,
    public val data: JsonValue? = null,
) : Exception(message) {
    /** The JSON text of the error object. */
    internal fun toJsonText(): String {
        val text = StringBuilder()
        text.append("{\"code\":").append(code).append(",\"message\":")
        JsonWriter.writeString(message, text)
        data?.let { text.append(",\"data\":").append(it.toJsonText()) }
        return text.append('}').toString()
    }
}

/** Why [Bridge.register] refused a method. */
public class BridgeRegistrationException internal constructor(
    /** Why it was refused. */
    public val reason: Reason,
    /** The method name. */
    public val name: String,
    message: String,
) : IllegalArgumentException(message) {
    /** The reasons. */
    public enum class Reason {
        /**
         * The name does not follow spec section 8: two or more lowerCamelCase
         * segments separated by `.`, at most 128 characters.
         */
        INVALID_NAME,

        /** The name is in the `slimbridge` module, which the protocol reserves. */
        RESERVED_NAME,

        /** A handler is already registered for this name. */
        ALREADY_REGISTERED,

        /**
         * The module name is not one lowerCamelCase segment, the first segment
         * of a valid method or event name (spec section 8).
         */
        INVALID_MODULE,

        /** An origin allowlist entry is not an origin of the form `scheme://host` or `scheme://host:port`. */
        INVALID_ORIGIN,
    }
}

/** Protocol-level rules shared by the core and its API. */
internal object ProtocolRules {
    /** The protocol versions this package supports (spec section 13.2). */
    val SUPPORTED_VERSIONS: List<Int> = listOf(1)

    /** The minimum size limit every implementation accepts (spec section 10). */
    const val MINIMUM_MAX_MESSAGE_SIZE = 1_048_576

    /** The default pre-handshake queue size bound (spec section 13.6): 16 MiB. The effective bound is the larger of this and the message size limit. */
    const val QUEUE_SIZE_LIMIT: Long = 16L * 1_048_576

    /**
     * How many received messages of a page may wait to be handled (spec
     * section 10.2). Their total size has a bound too, but small messages take
     * more memory than their size says.
     */
    const val BACKLOG_COUNT_LIMIT: Int = 65_536

    /** The reserved module prefix (spec section 8). */
    const val RESERVED_PREFIX = "slimbridge."

    /** The prefix of the request IDs the native side generates (spec section 7). */
    const val REQUEST_ID_PREFIX = "native-"

    /** The default call timeout, in milliseconds (spec section 9.3). */
    const val DEFAULT_CALL_TIMEOUT_MILLIS: Long = 30_000

    /** The longest method or event name (spec section 8). */
    private const val MAX_NAME_LENGTH = 128

    /** The longest ID (spec section 7). */
    private const val MAX_ID_LENGTH = 64

    /**
     * Whether [name] is a valid method or event name (spec section 8):
     * `^[a-z][a-zA-Z0-9]*([.][a-z][a-zA-Z0-9]*)+$`, at most 128 characters.
     */
    fun isValidName(name: String): Boolean {
        if (name.length > MAX_NAME_LENGTH) return false
        var index = 0
        var segments = 0
        while (true) {
            if (index >= name.length || name[index] !in 'a'..'z') return false
            index++
            while (index < name.length && name[index].let { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' }) {
                index++
            }
            segments++
            if (index == name.length) break
            if (name[index] != '.') return false
            index++
        }
        return segments >= 2
    }

    /**
     * Whether [module] is a valid module name: the first segment of a valid
     * method or event name (spec section 8), one lowerCamelCase segment.
     */
    fun isValidModuleName(module: String): Boolean = !module.contains('.') && isValidName("$module.a")

    /** The module of a valid method or event name: its first segment (spec section 8). */
    fun moduleOf(name: String): String = name.substringBefore('.')

    /** Whether [id] is a valid ID (spec section 7): 1 to 64 characters from U+0021 to U+007E. */
    fun isValidId(id: String): Boolean = id.length in 1..MAX_ID_LENGTH && id.all { it in '!'..'~' }

    /** The JSON text of a success response. */
    fun successResponse(id: String, resultText: String): String = "{\"id\":${JsonWriter.quoted(id)},\"result\":$resultText}"

    /** The JSON text of an error response. */
    fun errorResponse(id: String, error: BridgeError): String =
        "{\"id\":${JsonWriter.quoted(id)},\"error\":${error.toJsonText()}}"

    /** The JSON text of an event without data (spec section 6). */
    fun event(name: String): String = "{\"event\":${JsonWriter.quoted(name)}}"

    /**
     * The JSON text of an event with its optional `data` member (spec
     * section 6): `null` data omits the member, and [JsonNull] sends an
     * explicit `null`. Returns `null` when the text is over [maxBytes] UTF-8
     * bytes or the data nests deeper than the depth limit (spec section 10).
     */
    fun event(name: String, data: JsonValue?, maxBytes: Long): String? {
        val text = StringBuilder("{\"event\":").append(JsonWriter.quoted(name))
        if (data != null) {
            text.append(",\"data\":")
            // The event object adds one level and its closing brace.
            if (!writeBounded(data, text, maxBytes, closing = 1)) return null
        }
        return text.append('}').let { if (ProtocolRules.utf8Size(it) <= maxBytes) it.toString() else null }
    }

    /**
     * The JSON text of a request from the native side (spec section 4): [id]
     * and [method], and `params` when it is not `null`. [params] must be a
     * [JsonObject] or `null`. Returns `null` when the text is over [maxBytes]
     * UTF-8 bytes or the params nest deeper than the depth limit (spec
     * section 10).
     */
    fun request(id: String, method: String, params: JsonValue?, maxBytes: Long): String? {
        val text = StringBuilder("{\"id\":")
            .append(JsonWriter.quoted(id))
            .append(",\"method\":")
            .append(JsonWriter.quoted(method))
        if (params != null) {
            text.append(",\"params\":")
            // The request object adds one level and its closing brace.
            if (!writeBounded(params, text, maxBytes, closing = 1)) return null
        }
        return text.append('}').let { if (ProtocolRules.utf8Size(it) <= maxBytes) it.toString() else null }
    }

    /**
     * Writes [value] after the start of a message in [text], within [maxBytes]
     * for the whole message, counting the [closing] bytes still to come.
     * Returns whether the whole value was written.
     */
    private fun writeBounded(value: JsonValue, text: StringBuilder, maxBytes: Long, closing: Int): Boolean {
        val budget = maxBytes - ProtocolRules.utf8Size(text) - closing
        if (budget < 0) return false
        return JsonWriter.write(value, text, JsonParser.MAX_DEPTH - 1, budget) == JsonWriter.Outcome.WRITTEN
    }

    /**
     * The size of [text] in UTF-8 bytes (spec section 10). A lone surrogate
     * counts as U+FFFD (3 bytes), as `TextEncoder` encodes it.
     */
    fun utf8Size(text: CharSequence, start: Int = 0, end: Int = text.length): Long {
        var size = 0L
        var index = start
        while (index < end) {
            val char = text[index]
            size += when {
                char.code < 0x80 -> 1
                char.code < 0x800 -> 2
                char.isHighSurrogate() && index + 1 < end && text[index + 1].isLowSurrogate() -> {
                    index++
                    4
                }
                else -> 3
            }
            index++
        }
        return size
    }
}
