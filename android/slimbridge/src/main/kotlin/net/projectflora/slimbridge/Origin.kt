//
// Origins of web content and the per-module origin allowlist (issue #15),
// mirroring the Apple adapter (apple/Sources/SlimBridge/Origin.swift).
//

package net.projectflora.slimbridge

/**
 * An origin allowlist: the origins that may call the methods of one module
 * ([Bridge.setAllowedOrigins]), or the origins of the pages that the app's
 * events and calls may reach ([Bridge.setDeliveryAllowedOrigins]).
 *
 * Both are closed by default: without an allowlist, no origin is allowed.
 */
public sealed class AllowedOrigins {
    /**
     * Only these exact origins, each written `scheme://host` or
     * `scheme://host:port`, such as `https://app.example`. There are no
     * wildcards: `https://app.example` does not allow
     * `https://www.app.example` or `http://app.example`. An empty set allows
     * no origin.
     *
     * @property origins the origins on the list.
     */
    public class Origins(public val origins: Set<String>) : AllowedOrigins() {
        /** True when [other] is an [Origins] with the same set of origins. */
        override fun equals(other: Any?): Boolean = other is Origins && origins == other.origins

        /** The hash code of [origins]. */
        override fun hashCode(): Int = origins.hashCode()

        /** The set of origins, for logs. */
        override fun toString(): String = "AllowedOrigins.Origins($origins)"
    }

    /**
     * Any origin, opaque origins (`about:blank`, `data:`, `file:`, a page
     * loaded without a base URL) included. For a module, use it only when the
     * module is safe to expose to any web content. For delivery, the origin
     * rules of [Bridge.attach] still limit which pages are reached.
     */
    public object AnyOrigin : AllowedOrigins() {
        /** The fixed name, for logs. */
        override fun toString(): String = "AllowedOrigins.AnyOrigin"
    }
}

/**
 * The origin of web content (RFC 6454): a scheme, a host, and a port, compared
 * exactly after normalization.
 */
internal data class WebOrigin(
    /** The scheme, in lowercase. */
    val scheme: String,
    /**
     * The host, in lowercase, as Chromium reports it for every scheme (a page
     * at `app://Local/` has the origin `app://local`); an IPv6 address
     * without brackets, serialized as the URL Standard does; an IPv4 address
     * in dotted decimal.
     */
    val host: String,
    /**
     * The port, or `null` for the scheme's default port. An explicit `:0` is
     * kept as 0; no allowlist entry has that port.
     */
    val port: Int?,
) {
    companion object {
        /**
         * Parses an allowlist entry: `scheme://host` or `scheme://host:port`,
         * optionally followed by `/`. Returns `null` for anything else, such as
         * a missing scheme or host, a user, a path, a query, a fragment, a
         * wildcard, or a port outside 1...65535.
         */
        fun parse(text: String): WebOrigin? {
            val separator = text.indexOf("://")
            if (separator < 0) return null
            val scheme = text.substring(0, separator)
            // A scheme starts with a letter and continues with letters, digits,
            // `+`, `-`, or `.` (RFC 3986), as the platform's URL parser does.
            if (scheme.isEmpty() || !scheme.first().isASCIILetter() ||
                !scheme.all { it.isASCIILetterOrDigit() || it == '-' || it == '+' || it == '.' }
            ) return null
            // A path, query, fragment, or user must not be there: the entry is
            // only `scheme://host` or `scheme://host:port`, a trailing `/`
            // aside. Anything after the authority other than `/` is rejected.
            if (text.contains('@') || text.contains('?') || text.contains('#')) return null
            var authority = text.substring(separator + 3)
            if (authority.endsWith("/")) authority = authority.dropLast(1)
            if (authority.isEmpty()) return null

            val host: String
            val portText: String?
            if (authority.startsWith("[")) {
                val close = authority.indexOf(']')
                if (close < 0) return null
                val address = authority.substring(1, close)
                // A bracketed host is an IPv6 address: it must contain a colon
                // (so it is not a plain host name in brackets), and its
                // characters must be IPv6 characters. fromParts serializes it,
                // which rejects an address that is not valid.
                if (address.isEmpty() || !address.contains(':') || !address.all { it.isIPv6Character() }) return null
                host = "[$address]"
                val rest = authority.substring(close + 1)
                portText = when {
                    rest.isEmpty() -> null
                    rest.startsWith(":") -> rest.drop(1)
                    else -> return null
                }
            } else {
                val colon = authority.indexOf(':')
                host = if (colon < 0) authority else authority.substring(0, colon)
                portText = if (colon < 0) null else authority.substring(colon + 1)
                if (host.isEmpty() || !host.all { it.isHostCharacter() }) return null
            }

            val port: Int? = if (portText == null) {
                null
            } else {
                if (portText.isEmpty() || !portText.all { it.isASCIIDigit() }) return null
                val value = portText.toIntOrNull() ?: return null
                if (value !in 1..65535) return null
                value
            }
            return fromParts(scheme, host, port ?: 0, explicitZeroPort = false)
        }

        /**
         * Creates an origin from its parts, as the platform reports them.
         *
         * Returns `null` for an opaque origin (an empty scheme or host), for a
         * host with `:` that is not a valid IPv6 address, for a host of a
         * special scheme (`http`, `https`, `ws`, `wss`, `ftp`, `file`) that
         * ends in a number but is not a valid IPv4 address, and for a port
         * outside 0...65535. A port of 0, or the scheme's default port, is
         * stored as `null`, unless [explicitZeroPort] says the frame's URL has
         * `:0`.
         */
        fun fromParts(scheme: String, host: String, port: Int, explicitZeroPort: Boolean = false): WebOrigin? {
            var host = host
            if (host.startsWith("[") && host.endsWith("]") && host.length >= 2) {
                host = host.drop(1).dropLast(1)
            }
            if (scheme.isEmpty() || host.isEmpty() || port !in 0..65535) return null
            val scheme = scheme.lowercase()
            if (host.contains(':')) {
                // The same IPv6 address can be written in many ways; compare the
                // one form the URL Standard serializes.
                host = serializeIPv6(host) ?: return null
            } else if (scheme in SPECIAL_SCHEMES && endsInANumber(host)) {
                // So can an IPv4 address (`127.1`, `0x7f.0.0.1`, `0177.0.0.1`),
                // in the host of a special scheme. Other schemes have opaque
                // hosts, which are not parsed as IPv4 addresses.
                host = serializeIPv4(host) ?: return null
            }
            // The platform lowercases the host of every origin, custom schemes
            // included: a page at `app://Local/` has the origin `app://local`.
            val normalizedHost = host.lowercase()
            val normalizedPort = when {
                port == 0 -> if (explicitZeroPort) 0 else null
                port == DEFAULT_PORTS[scheme] -> null
                else -> port
            }
            return WebOrigin(scheme, normalizedHost, normalizedPort)
        }

        /**
         * Parses [text] as an IPv6 address without brackets and serializes it
         * as the URL Standard does: lowercase hexadecimal pieces without
         * leading zeros, the first longest run of two or more zero pieces
         * written `::`, and an embedded IPv4 address written as two pieces.
         * Returns `null` if [text] is not a valid IPv6 address.
         *
         * This follows the URL Standard's IPv6 parser.
         */
        fun serializeIPv6(text: String): String? {
            val input = text.toByteArray()
            val address = IntArray(8)
            var pieceIndex = 0
            var compress = -1
            var pointer = 0

            if (input.isNotEmpty() && input[0] == ':'.code.toByte()) {
                if (input.size < 2 || input[1] != ':'.code.toByte()) return null
                pointer = 2
                pieceIndex = 1
                compress = pieceIndex
            }
            while (pointer < input.size) {
                if (pieceIndex >= 8) return null
                if (input[pointer] == ':'.code.toByte()) {
                    if (compress >= 0) return null
                    pointer++
                    pieceIndex++
                    compress = pieceIndex
                    continue
                }
                var value = 0
                var length = 0
                while (length < 4 && pointer < input.size) {
                    val digit = hexValue(input[pointer]) ?: break
                    value = value * 0x10 + digit
                    pointer++
                    length++
                }
                if (pointer < input.size && input[pointer] == '.'.code.toByte()) {
                    // An embedded IPv4 address fills the last two pieces.
                    if (length == 0 || pieceIndex > 6) return null
                    pointer -= length
                    var numbersSeen = 0
                    while (pointer < input.size) {
                        if (numbersSeen > 0) {
                            if (input[pointer] != '.'.code.toByte() || numbersSeen >= 4) return null
                            pointer++
                        }
                        if (pointer >= input.size) return null
                        val first = decimalValue(input[pointer]) ?: return null
                        var number = first
                        pointer++
                        while (pointer < input.size) {
                            val digit = decimalValue(input[pointer]) ?: break
                            // No leading zeros, and at most 255.
                            if (number == 0) return null
                            number = number * 10 + digit
                            if (number > 255) return null
                            pointer++
                        }
                        address[pieceIndex] = address[pieceIndex] * 0x100 + number
                        numbersSeen++
                        if (numbersSeen == 2 || numbersSeen == 4) pieceIndex++
                    }
                    if (numbersSeen != 4) return null
                    break
                } else if (pointer < input.size && input[pointer] == ':'.code.toByte()) {
                    pointer++
                    if (pointer >= input.size) return null
                } else if (pointer < input.size) {
                    return null
                }
                address[pieceIndex] = value
                pieceIndex++
            }

            if (compress >= 0) {
                var swaps = pieceIndex - compress
                pieceIndex = 7
                while (pieceIndex != 0 && swaps > 0) {
                    val temp = address[pieceIndex]
                    address[pieceIndex] = address[compress + swaps - 1]
                    address[compress + swaps - 1] = temp
                    pieceIndex--
                    swaps--
                }
            } else if (pieceIndex != 8) {
                return null
            }

            // Find the first longest run of two or more zero pieces.
            var compressed = -1
            var longest = 1
            var index = 0
            while (index < 8) {
                if (address[index] != 0) {
                    index++
                    continue
                }
                var end = index
                while (end < 8 && address[end] == 0) end++
                if (end - index > longest) {
                    compressed = index
                    longest = end - index
                }
                index = end
            }

            val output = StringBuilder()
            var piece = 0
            while (piece < 8) {
                if (piece == compressed) {
                    if (piece == 0) output.append("::") else output.append(':')
                    piece += longest
                    continue
                }
                output.append(Integer.toHexString(address[piece]))
                if (piece != 7) output.append(':')
                piece++
            }
            return output.toString()
        }

        /**
         * Parses [text] as an IPv4 address and serializes it as the URL
         * Standard does: four decimal numbers in 0...255 joined by `.`. Returns
         * `null` if [text] is not a valid IPv4 address.
         *
         * This follows the URL Standard's IPv4 parser: one to four parts (a
         * trailing `.` aside), each decimal, octal (a leading `0`), or
         * hexadecimal (`0x`); every part but the last at most 255, and the last
         * filling the remaining bytes, so `127.1` is `127.0.0.1`.
         */
        fun serializeIPv4(text: String): String? {
            val parts = text.split('.').toMutableList()
            // A trailing `.` aside: `127.0.0.1.` is the address 127.0.0.1.
            if (parts[parts.size - 1].isEmpty() && parts.size > 1) parts.removeAt(parts.size - 1)
            if (parts.size > 4) return null
            val numbers = mutableListOf<Long>()
            for (part in parts) {
                val number = ipv4Number(part) ?: return null
                numbers.add(number)
            }
            if (numbers.isEmpty()) return null
            val last = numbers[numbers.size - 1]
            numbers.removeAt(numbers.size - 1)
            if (numbers.any { it > 255 } || last >= 1L shl (8 * (4 - numbers.size))) return null
            var address = last
            for ((counter, number) in numbers.withIndex()) {
                address += number shl (8 * (3 - counter))
            }
            return listOf(24, 16, 8, 0).joinToString(".") { ((address shr it) and 0xff).toString() }
        }

        /**
         * Parses one part of an IPv4 address: decimal, octal after a leading
         * `0`, or hexadecimal after `0x` or `0X` (`0x` alone is 0). Returns
         * `null` for an empty part or a digit outside the radix. Values too
         * large for any IPv4 address are clamped, so they never overflow.
         */
        private fun ipv4Number(part: String): Long? {
            if (part.isEmpty()) return null
            var input = part
            var radix = 10
            if (input.length >= 2 && input[0] == '0' && (input[1] == 'x' || input[1] == 'X')) {
                input = input.drop(2)
                radix = 16
            } else if (input.length >= 2 && input[0] == '0') {
                input = input.drop(1)
                radix = 8
            }
            // `0x` alone is 0, as the URL Standard parses it.
            var value = 0L
            for (char in input) {
                val digit = when {
                    char in '0'..'9' -> char.code - '0'.code
                    char in 'a'..'f' -> char.code - 'a'.code + 10
                    char in 'A'..'F' -> char.code - 'A'.code + 10
                    else -> return null
                }
                if (digit >= radix) return null
                value = minOf(value * radix + digit, 1L shl 33)
            }
            return value
        }

        private fun hexValue(byte: Byte): Int? = when {
            byte in 0x30.toByte().rangeTo(0x39.toByte()) -> byte - 0x30
            byte in 0x61.toByte().rangeTo(0x66.toByte()) -> byte - 0x61 + 10
            byte in 0x41.toByte().rangeTo(0x46.toByte()) -> byte - 0x41 + 10
            else -> null
        }

        private fun decimalValue(byte: Byte): Int? =
            if (byte in 0x30.toByte().rangeTo(0x39.toByte())) byte - 0x30 else null

        private val DEFAULT_PORTS = mapOf("http" to 80, "https" to 443, "ws" to 80, "wss" to 443)

        /**
         * The URL Standard's special schemes, whose hosts are domains or IP
         * addresses rather than opaque text.
         */
        private val SPECIAL_SCHEMES = setOf("ftp", "file", "http", "https", "ws", "wss")

        /**
         * Whether the host [text] ends in a number, so that the URL Standard
         * parses it as an IPv4 address: its last label (a trailing `.` aside)
         * is decimal digits, or a number that [ipv4Number] accepts, such as
         * `0x7f`.
         */
        private fun endsInANumber(text: String): Boolean {
            val parts = text.split('.').toMutableList()
            if (parts[parts.size - 1].isEmpty() && parts.size > 1) parts.removeAt(parts.size - 1)
            val last = parts[parts.size - 1]
            if (last.isNotEmpty() && last.all { it.isASCIIDigit() }) return true
            return ipv4Number(last) != null
        }
    }
}

/** Whether [this] is an ASCII digit. */
private fun Char.isASCIIDigit(): Boolean = this in '0'..'9'

/** Whether [this] is an ASCII letter. */
private fun Char.isASCIILetter(): Boolean = this in 'a'..'z' || this in 'A'..'Z'

/** Whether [this] is an ASCII letter or digit. */
private fun Char.isASCIILetterOrDigit(): Boolean = this in 'a'..'z' || this in 'A'..'Z' || this in '0'..'9'

/**
 * Whether [this] may appear in an allowlist entry's host name or IPv4 address:
 * an ASCII letter or digit, `-`, `.`, or `_`. This rejects wildcards (`*`),
 * Unicode, and percent-encoding, which no origin that the platform reports
 * contains.
 */
private fun Char.isHostCharacter(): Boolean =
    this in 'a'..'z' || this in 'A'..'Z' || this in '0'..'9' || this == '-' || this == '.' || this == '_'

/**
 * Whether [this] may appear between the brackets of an IPv6 address: a
 * hexadecimal digit, `:`, or the `.` of an embedded IPv4 address.
 */
private fun Char.isIPv6Character(): Boolean =
    this in 'a'..'f' || this in 'A'..'F' || this in '0'..'9' || this == ':' || this == '.'

/** The origin as text: `scheme://host` or `scheme://host:port`. */
internal fun WebOrigin.describe(): String {
    val hostText = if (host.contains(':')) "[$host]" else host
    return if (port == null) "$scheme://$hostText" else "$scheme://$hostText:$port"
}

/**
 * The allowlist of one module, or of delivery, with its origins parsed.
 */
internal class OriginRule private constructor(
    private val origins: Set<WebOrigin>?,
) {
    companion object {
        /**
         * Parses [allowed], or throws [BridgeOriginException] for the first
         * entry (in sorted order) that is not a valid origin.
         */
        fun parse(allowed: AllowedOrigins): OriginRule = when (allowed) {
            is AllowedOrigins.AnyOrigin -> OriginRule(null)
            is AllowedOrigins.Origins -> {
                val origins = mutableSetOf<WebOrigin>()
                for (text in allowed.origins.sorted()) {
                    val origin = WebOrigin.parse(text) ?: throw BridgeOriginException(text)
                    origins.add(origin)
                }
                OriginRule(origins)
            }
        }
    }

    /**
     * Whether the allowlist allows web content from [origin] (`null` for an
     * opaque origin).
     */
    fun allows(origin: WebOrigin?): Boolean = when {
        origins == null -> true
        origin == null -> false
        else -> origin in origins
    }
}

/**
 * An entry of an origin allowlist is not an origin of the form
 * `scheme://host` or `scheme://host:port`. [Bridge.setAllowedOrigins] and
 * [Bridge.setDeliveryAllowedOrigins] wrap it in a
 * [BridgeRegistrationException] with
 * [BridgeRegistrationException.Reason.INVALID_ORIGIN] before it reaches the
 * app.
 *
 * @property entry the entry that is not an origin.
 */
internal class BridgeOriginException internal constructor(
    public val entry: String,
) : IllegalArgumentException("Not a valid origin: $entry")
