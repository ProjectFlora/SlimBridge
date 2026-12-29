//
// A strict JSON parser that detects duplicate member names (spec §2).
//
// Foundation's `JSONSerialization` and `JSONDecoder` silently keep one value
// of a duplicated member, which the spec does not allow a receiver to do, so
// messages are parsed here first.
//

/// Why a JSON text could not be parsed.
enum JSONParseError: Error, Equatable {
    /// The text is not valid JSON. `offset` is the UTF-8 byte offset.
    case syntax(offset: Int, reason: String)
    /// An object has two members with this name (compared after unescaping,
    /// by exact UTF-16 code units). A lone surrogate in `name` is U+FFFD.
    case duplicateMember(name: String)
    /// Arrays and objects are nested deeper than ``JSONParser/maxDepth``
    /// (spec §10).
    case tooDeep
}

/// Parses one JSON text ([RFC 8259](https://www.rfc-editor.org/rfc/rfc8259)).
struct JSONParser {
    /// The deepest nesting of arrays and objects accepted. Deeper input is
    /// rejected as ``JSONParseError/tooDeep``, so that parsing never exhausts
    /// the stack. Spec §10 requires implementations to accept at least 512
    /// levels.
    static let maxDepth = 512

    private let bytes: [UInt8]
    private var index = 0
    private var depth = 0
    /// The first duplicate member name found, if any.
    private var duplicate: String?

    private init(_ text: String) {
        bytes = Array(text.utf8)
    }

    /// Whether `text` is exactly one JSON number, without whitespace.
    static func isNumber(_ text: String) -> Bool {
        var parser = JSONParser(text)
        guard (try? parser.parseNumber()) != nil else { return false }
        return parser.index == parser.bytes.count
    }

    /// Whether the arrays and objects in `text` nest deeper than
    /// ``maxDepth``, counting each `{` and `[` outside a string as one level,
    /// as ``parse`` counts them.
    ///
    /// The sending side of spec §10.1 uses it on the text it is about to
    /// send: a message the receiver would drop as too deep must not be sent.
    /// It scans the text without parsing it, so it also checks a text built
    /// from a ``JSONValue`` or written by an encoder. UTF-8 sequences never
    /// contain an ASCII structural byte, so scanning the UTF-8 bytes is safe;
    /// text that is not valid JSON only confuses the count, which cannot
    /// matter here because only well-formed text is sent.
    static func exceedsNestingDepth(_ text: String) -> Bool {
        var depth = 0
        var inString = false
        var escaped = false
        for byte in text.utf8 {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
            } else if byte == UInt8(ascii: "\"") {
                inString = true
            } else if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") {
                depth += 1
                if depth > maxDepth { return true }
            } else if byte == UInt8(ascii: "}") || byte == UInt8(ascii: "]") {
                depth -= 1
            }
        }
        return false
    }

    /// Parses `text`, which must hold exactly one JSON value, with optional
    /// whitespace around it.
    static func parse(_ text: String) throws -> JSONValue {
        var parser = JSONParser(text)
        parser.skipWhitespace()
        let value = try parser.parseValue()
        parser.skipWhitespace()
        guard parser.index == parser.bytes.count else {
            throw parser.syntaxError("unexpected text after the value")
        }
        // Reported only once the whole text is known to be valid JSON, so
        // that invalid JSON is always a syntax error (spec §11 checks "not
        // valid JSON" first).
        if let name = parser.duplicate { throw JSONParseError.duplicateMember(name: name) }
        return value
    }

    // MARK: - Values

    private mutating func parseValue() throws -> JSONValue {
        guard index < bytes.count else { throw syntaxError("unexpected end of text") }
        switch bytes[index] {
        case UInt8(ascii: "{"): return try parseObject()
        case UInt8(ascii: "["): return try parseArray()
        case UInt8(ascii: "\""): return .string(try parseString())
        case UInt8(ascii: "t"): try expectLiteral("true"); return .bool(true)
        case UInt8(ascii: "f"): try expectLiteral("false"); return .bool(false)
        case UInt8(ascii: "n"): try expectLiteral("null"); return .null
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return .number(try parseNumber())
        default: throw syntaxError("unexpected character")
        }
    }

    private mutating func enter() throws {
        depth += 1
        if depth > JSONParser.maxDepth { throw JSONParseError.tooDeep }
    }

    private mutating func parseObject() throws -> JSONValue {
        try enter()
        index += 1 // {
        var members: [JSONValue.Key: JSONValue] = [:]
        skipWhitespace()
        if peek(UInt8(ascii: "}")) {
            index += 1
            depth -= 1
            return .object(members)
        }
        while true {
            guard peek(UInt8(ascii: "\"")) else { throw syntaxError("expected a member name") }
            let name = JSONValue.Key(codeUnits: try parseStringCodeUnits())
            skipWhitespace()
            guard peek(UInt8(ascii: ":")) else { throw syntaxError("expected ':'") }
            index += 1
            skipWhitespace()
            let value = try parseValue()
            // Compared by exact UTF-16 code units (see `JSONValue.Key`), so
            // that canonically equivalent names, and names that differ only
            // in a lone surrogate, are not duplicates.
            if members.updateValue(value, forKey: name) != nil, duplicate == nil {
                duplicate = name.name
            }
            skipWhitespace()
            guard index < bytes.count else { throw syntaxError("unexpected end of text in an object") }
            if bytes[index] == UInt8(ascii: ",") {
                index += 1
                skipWhitespace()
            } else if bytes[index] == UInt8(ascii: "}") {
                index += 1
                depth -= 1
                return .object(members)
            } else {
                throw syntaxError("expected ',' or '}'")
            }
        }
    }

    private mutating func parseArray() throws -> JSONValue {
        try enter()
        index += 1 // [
        var elements: [JSONValue] = []
        skipWhitespace()
        if peek(UInt8(ascii: "]")) {
            index += 1
            depth -= 1
            return .array(elements)
        }
        while true {
            elements.append(try parseValue())
            skipWhitespace()
            guard index < bytes.count else { throw syntaxError("unexpected end of text in an array") }
            if bytes[index] == UInt8(ascii: ",") {
                index += 1
                skipWhitespace()
            } else if bytes[index] == UInt8(ascii: "]") {
                index += 1
                depth -= 1
                return .array(elements)
            } else {
                throw syntaxError("expected ',' or ']'")
            }
        }
    }

    private mutating func expectLiteral(_ literal: StaticString) throws {
        let count = literal.utf8CodeUnitCount
        guard index + count <= bytes.count else { throw syntaxError("invalid literal") }
        let expected = UnsafeBufferPointer(start: literal.utf8Start, count: count)
        for offset in 0..<count where bytes[index + offset] != expected[offset] {
            throw syntaxError("invalid literal")
        }
        index += count
    }

    /// Parses a number and returns its text, unchanged.
    private mutating func parseNumber() throws -> String {
        let start = index
        if peek(UInt8(ascii: "-")) { index += 1 }
        guard index < bytes.count, isDigit(bytes[index]) else { throw syntaxError("invalid number") }
        if bytes[index] == UInt8(ascii: "0") {
            index += 1
        } else {
            skipDigits()
        }
        if peek(UInt8(ascii: ".")) {
            index += 1
            guard index < bytes.count, isDigit(bytes[index]) else { throw syntaxError("invalid number") }
            skipDigits()
        }
        if peek(UInt8(ascii: "e")) || peek(UInt8(ascii: "E")) {
            index += 1
            if peek(UInt8(ascii: "+")) || peek(UInt8(ascii: "-")) { index += 1 }
            guard index < bytes.count, isDigit(bytes[index]) else { throw syntaxError("invalid number") }
            skipDigits()
        }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    /// Parses a string literal and returns its unescaped value.
    ///
    /// A lone surrogate escape (`"\ud800"`) is valid JSON but has no Unicode
    /// scalar value: it becomes U+FFFD, as when JavaScript text is encoded as
    /// UTF-8.
    private mutating func parseString() throws -> String {
        String(decoding: try parseStringCodeUnits(), as: UTF16.self)
    }

    /// Parses a string literal and returns its unescaped UTF-16 code units,
    /// as JavaScript reads it: lone surrogates are kept.
    private mutating func parseStringCodeUnits() throws -> [UInt16] {
        index += 1 // opening quote
        var units: [UInt16] = []
        var runStart = index
        while true {
            guard index < bytes.count else { throw syntaxError("unterminated string") }
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                appendRun(runStart..<index, to: &units)
                index += 1
                return units
            }
            if byte < 0x20 {
                throw syntaxError("control character in a string")
            }
            if byte == UInt8(ascii: "\\") {
                appendRun(runStart..<index, to: &units)
                try parseEscape(into: &units)
                runStart = index
                continue
            }
            index += 1
        }
    }

    /// Appends the UTF-16 code units of unescaped text. A run ends only at
    /// an ASCII byte, so it never splits a UTF-8 sequence.
    private func appendRun(_ range: Range<Int>, to units: inout [UInt16]) {
        guard !range.isEmpty else { return }
        units.append(contentsOf: String(decoding: bytes[range], as: UTF8.self).utf16)
    }

    private mutating func parseEscape(into units: inout [UInt16]) throws {
        index += 1 // backslash
        guard index < bytes.count else { throw syntaxError("unterminated escape") }
        let byte = bytes[index]
        index += 1
        switch byte {
        case UInt8(ascii: "\""): units.append(0x22)
        case UInt8(ascii: "\\"): units.append(0x5C)
        case UInt8(ascii: "/"): units.append(0x2F)
        case UInt8(ascii: "b"): units.append(0x08)
        case UInt8(ascii: "f"): units.append(0x0C)
        case UInt8(ascii: "n"): units.append(0x0A)
        case UInt8(ascii: "r"): units.append(0x0D)
        case UInt8(ascii: "t"): units.append(0x09)
        // A `\u` escape is one UTF-16 code unit: the two escapes of a
        // surrogate pair form the pair again in `units`.
        case UInt8(ascii: "u"): units.append(try parseHex4())
        default:
            throw syntaxError("invalid escape")
        }
    }

    private mutating func parseHex4() throws -> UInt16 {
        guard index + 4 <= bytes.count else { throw syntaxError("invalid \\u escape") }
        var value: UInt16 = 0
        for _ in 0..<4 {
            let byte = bytes[index]
            let digit: UInt16
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt16(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt16(byte - UInt8(ascii: "a") + 10)
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = UInt16(byte - UInt8(ascii: "A") + 10)
            default: throw syntaxError("invalid \\u escape")
            }
            value = value << 4 | digit
            index += 1
        }
        return value
    }

    // MARK: - Helpers

    private func peek(_ byte: UInt8) -> Bool {
        index < bytes.count && bytes[index] == byte
    }

    private func isDigit(_ byte: UInt8) -> Bool {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
    }

    private mutating func skipDigits() {
        while index < bytes.count, isDigit(bytes[index]) { index += 1 }
    }

    private mutating func skipWhitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D: index += 1
            default: return
            }
        }
    }

    private func syntaxError(_ reason: String) -> JSONParseError {
        .syntax(offset: index, reason: reason)
    }
}
