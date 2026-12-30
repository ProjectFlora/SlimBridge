//
// A JSON value, as the bridge reads it from a message and writes it to one.
//

import Foundation

/// A JSON value ([RFC 8259](https://www.rfc-editor.org/rfc/rfc8259)).
///
/// Numbers keep the exact text they were written with (`.number("0.80")`),
/// so that no precision is lost between the wire and the application. Object
/// members are unordered; ``jsonText`` writes them sorted by name. Member
/// names are ``Key``s, compared by their exact UTF-16 code units (lone
/// surrogates included) as JSON text and JavaScript compare them.
///
/// `JSONValue` is `Codable`, so a handler can take it as its parameters type
/// (to read `params` without a fixed shape) and return it as its result. It is
/// also the type of ``BridgeError/data``.
public enum JSONValue: Sendable, Equatable, Hashable {
    /// The JSON null.
    case null
    /// A JSON boolean.
    case bool(Bool)
    /// A number, as its JSON text (for example `"42"`, `"-0.5"`, or `"1e3"`).
    case number(String)
    /// A JSON string.
    case string(String)
    /// A JSON array, whose elements keep their order.
    case array([JSONValue])
    /// A JSON object, keyed by ``Key``.
    case object([Key: JSONValue])

    /// The JSON text of this value, without insignificant whitespace.
    ///
    /// Object members are written sorted by name, so the text is stable.
    /// A member name with a lone surrogate is written with a `\uXXXX`
    /// escape, as `JSON.stringify` writes it, so that it stays distinct.
    public var jsonText: String {
        var output = ""
        write(to: &output, keepsLoneSurrogates: true)
        return output
    }

    /// ``jsonText``, but with lone surrogates in member names written as
    /// U+FFFD, for parsers that reject lone surrogate escapes, such as
    /// Foundation's `JSONDecoder`.
    var jsonTextReplacingLoneSurrogates: String {
        var output = ""
        write(to: &output, keepsLoneSurrogates: false)
        return output
    }

    /// One step of ``write(to:keepsLoneSurrogates:)``.
    private enum WriteStep {
        case value(JSONValue)
        case member(Key)
        case text(String)
    }

    /// Writes this value with an explicit stack of pending steps rather than
    /// one call per level: a value may nest 512 levels deep (spec §10), and
    /// handler results are written off the main actor, on threads whose
    /// stacks are too small for that many recursive calls.
    private func write(to output: inout String, keepsLoneSurrogates: Bool) {
        var pending: [WriteStep] = [.value(self)]
        while let step = pending.popLast() {
            switch step {
            case .text(let text):
                output += text
            case .member(let key):
                if keepsLoneSurrogates {
                    JSONValue.writeString(codeUnits: key.codeUnits, to: &output)
                } else {
                    JSONValue.writeString(key.name, to: &output)
                }
                output += ":"
            case .value(.null):
                output += "null"
            case .value(.bool(let value)):
                output += value ? "true" : "false"
            case .value(.number(let text)):
                output += text
            case .value(.string(let value)):
                JSONValue.writeString(value, to: &output)
            case .value(.array(let elements)):
                output += "["
                // Pushed in reverse, so that they are popped in order.
                pending.append(.text("]"))
                for (index, element) in elements.enumerated().reversed() {
                    pending.append(.value(element))
                    if index > 0 { pending.append(.text(",")) }
                }
            case .value(.object(let members)):
                output += "{"
                pending.append(.text("}"))
                for (index, key) in members.keys.sorted().enumerated().reversed() {
                    pending.append(.value(members[key]!))
                    pending.append(.member(key))
                    if index > 0 { pending.append(.text(",")) }
                }
            }
        }
    }

    /// Writes `value` as a JSON string literal.
    static func writeString(_ value: String, to output: inout String) {
        output += "\""
        for scalar in value.unicodeScalars {
            writeEscaped(scalar, to: &output)
        }
        output += "\""
    }

    /// Writes UTF-16 code units as a JSON string literal. A lone surrogate is
    /// written as a `\uXXXX` escape, which JSON allows.
    static func writeString(codeUnits units: [UInt16], to output: inout String) {
        output += "\""
        var index = 0
        while index < units.count {
            let unit = units[index]
            if let scalar = Unicode.Scalar(unit) {
                writeEscaped(scalar, to: &output)
                index += 1
            } else if UTF16.isLeadSurrogate(unit), index + 1 < units.count, UTF16.isTrailSurrogate(units[index + 1]) {
                let value = 0x10000 + (UInt32(unit - 0xD800) << 10) + UInt32(units[index + 1] - 0xDC00)
                output.unicodeScalars.append(Unicode.Scalar(value)!)
                index += 2
            } else {
                writeUnicodeEscape(UInt32(unit), to: &output)
                index += 1
            }
        }
        output += "\""
    }

    private static func writeEscaped(_ scalar: Unicode.Scalar, to output: inout String) {
        switch scalar {
        case "\"": output += "\\\""
        case "\\": output += "\\\\"
        case "\n": output += "\\n"
        case "\r": output += "\\r"
        case "\t": output += "\\t"
        case "\u{08}": output += "\\b"
        case "\u{0C}": output += "\\f"
        default:
            if scalar.value < 0x20 {
                writeUnicodeEscape(scalar.value, to: &output)
            } else {
                output.unicodeScalars.append(scalar)
            }
        }
    }

    private static func writeUnicodeEscape(_ value: UInt32, to output: inout String) {
        let hex = String(value, radix: 16)
        output += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
    }

    /// `value` as a JSON string literal.
    static func quoted(_ value: String) -> String {
        var output = ""
        writeString(value, to: &output)
        return output
    }
}

// MARK: - Member names

extension JSONValue {
    /// The name of an object member.
    ///
    /// Names are compared by their exact UTF-16 code units, as JavaScript
    /// compares them. Swift's `String` comparison would treat canonically
    /// equivalent names, such as `"\u{E9}"` and `"e\u{301}"`, as the same
    /// name, although they are distinct members.
    ///
    /// A name read from a message keeps any lone surrogate escape
    /// (`"\ud800"`), which a Swift `String` cannot hold, so that it stays
    /// distinct from other names, such as `"�"`. ``name`` shows such a
    /// surrogate as U+FFFD, and ``JSONValue/jsonText`` writes it back as an
    /// escape.
    public struct Key: Hashable, Comparable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
        /// The name, unescaped. A lone surrogate appears as U+FFFD.
        public let name: String

        /// The name's UTF-16 code units, lone surrogates included.
        let codeUnits: [UInt16]

        /// Creates a key for the member name.
        public init(_ name: String) {
            self.name = name
            codeUnits = Array(name.utf16)
        }

        /// Creates a key for the member name, as a string literal.
        public init(stringLiteral value: String) {
            self.init(value)
        }

        init(codeUnits: [UInt16]) {
            name = String(decoding: codeUnits, as: UTF16.self)
            self.codeUnits = codeUnits
        }

        /// The name, for printing and interpolation.
        public var description: String { name }

        /// Compares two keys by their exact UTF-16 code units.
        public static func == (lhs: Key, rhs: Key) -> Bool {
            lhs.codeUnits == rhs.codeUnits
        }

        /// Hashes the key's UTF-16 code units.
        public func hash(into hasher: inout Hasher) {
            hasher.combine(codeUnits)
        }

        /// Orders names by their UTF-16 code units, as JavaScript sorts strings.
        public static func < (lhs: Key, rhs: Key) -> Bool {
            lhs.codeUnits.lexicographicallyPrecedes(rhs.codeUnits)
        }
    }
}

// MARK: - Validation

extension JSONValue {
    /// Whether every number in this value is a valid JSON number text, so
    /// that ``jsonText`` is valid JSON.
    ///
    /// Like ``jsonText``, it walks the value with an explicit stack, so that
    /// a value nested 512 levels deep can be checked off the main actor.
    var hasValidNumbers: Bool {
        var pending: [JSONValue] = [self]
        while let value = pending.popLast() {
            switch value {
            case .null, .bool, .string:
                continue
            case .number(let text):
                guard JSONParser.isNumber(text) else { return false }
            case .array(let elements):
                pending.append(contentsOf: elements)
            case .object(let members):
                pending.append(contentsOf: members.values)
            }
        }
        return true
    }

    /// The value of the JSON number `text` as an `Int32`, or `nil` when the
    /// text is not a JSON number or its value is not an integer in the
    /// `Int32` range.
    ///
    /// The value counts, not the spelling: `1`, `1.0`, `1e0`, and `10E-1` are
    /// all 1, as `Number.isInteger` sees them in JavaScript.
    static func exactInt32(_ text: String) -> Int32? {
        guard JSONParser.isNumber(text) else { return nil }
        let bytes = Array(text.utf8)
        var index = 0
        let isNegative = bytes[0] == UInt8(ascii: "-")
        if isNegative { index += 1 }

        // The significand's digits (0-9), and how many follow the point.
        var digits: [UInt8] = []
        var fractionCount = 0
        var isInFraction = false
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "e") || byte == UInt8(ascii: "E") { break }
            if byte == UInt8(ascii: ".") {
                isInFraction = true
            } else {
                digits.append(byte - UInt8(ascii: "0"))
                if isInFraction { fractionCount += 1 }
            }
            index += 1
        }

        // The exponent, capped: any larger one is out of range anyway.
        var exponent = 0
        if index < bytes.count {
            index += 1 // e
            var isExponentNegative = false
            if bytes[index] == UInt8(ascii: "+") {
                index += 1
            } else if bytes[index] == UInt8(ascii: "-") {
                isExponentNegative = true
                index += 1
            }
            while index < bytes.count {
                exponent = min(exponent * 10 + Int(bytes[index] - UInt8(ascii: "0")), 100_000_000)
                index += 1
            }
            if isExponentNegative { exponent = -exponent }
        }

        // value = significant digits × 10^scale
        guard let first = digits.firstIndex(where: { $0 != 0 }),
              let last = digits.lastIndex(where: { $0 != 0 }) else { return 0 }
        let scale = exponent - fractionCount + (digits.count - 1 - last)
        let significant = digits[first...last]
        guard scale >= 0, significant.count + scale <= 10 else { return nil }
        var magnitude: Int64 = 0
        for digit in significant {
            magnitude = magnitude * 10 + Int64(digit)
        }
        for _ in 0..<scale {
            magnitude *= 10
        }
        return Int32(exactly: isNegative ? -magnitude : magnitude)
    }
}

// MARK: - Literals

extension JSONValue: ExpressibleByBooleanLiteral {
    /// Creates a boolean.
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    /// Creates a number from an integer literal.
    public init(integerLiteral value: Int) { self = .number(String(value)) }
}

extension JSONValue: ExpressibleByFloatLiteral {
    /// Creates a number from a float literal.
    public init(floatLiteral value: Double) { self = .number(String(value)) }
}

extension JSONValue: ExpressibleByStringLiteral {
    /// Creates a string.
    public init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByArrayLiteral {
    /// Creates an array.
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    /// Creates an object. A name given twice keeps the last value.
    public init(dictionaryLiteral elements: (Key, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

// MARK: - Codable

extension JSONValue: Codable {
    /// Decodes a JSON value from a decoder.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .number(String(value))
        } else if let value = try? container.decode(UInt64.self) {
            self = .number(String(value))
        } else if let value = try? container.decode(Double.self) {
            self = .number(String(value))
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(Dictionary(value.map { (Key($0.key), $0.value) }, uniquingKeysWith: { first, _ in first }))
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a JSON value")
        }
    }

    /// Encodes this value into an encoder. A number's text is written
    /// through the integer type that holds it exactly, or through a finite
    /// `Double` that may round; text that is not a JSON number, or a number
    /// no finite `Double` can hold, makes encoding throw.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .number(let text):
            // Encoders have no way to write a number's text as is: use the
            // closest type that represents it exactly, if any. Swift's
            // number initializers also accept text that is not JSON, such as
            // `01`, `+1`, or `0x10`, so check the JSON grammar first.
            guard JSONParser.isNumber(text) else {
                throw EncodingError.invalidValue(
                    text,
                    EncodingError.Context(codingPath: encoder.codingPath, debugDescription: "Not valid JSON number text: \(text)")
                )
            }
            if let value = Int64(text) {
                try container.encode(value)
            } else if let value = UInt64(text) {
                try container.encode(value)
            } else if let value = Double(text), value.isFinite {
                try container.encode(value)
            } else {
                throw EncodingError.invalidValue(
                    text,
                    EncodingError.Context(codingPath: encoder.codingPath, debugDescription: "Not a finite JSON number: \(text)")
                )
            }
        case .string(let value):
            try container.encode(value)
        case .array(let elements):
            try container.encode(elements)
        case .object(let members):
            // Encoders key members by `String`, which cannot keep both of two
            // canonically equivalent names, or of two names that differ only
            // in a lone surrogate. Rather than drop a member, fail. The bridge
            // writes `JSONValue` results with `jsonText` instead, which keeps
            // both; this path is for a `JSONValue` inside another `Encodable`.
            var byName: [String: JSONValue] = [:]
            for (key, value) in members {
                if byName.updateValue(value, forKey: key.name) != nil {
                    throw EncodingError.invalidValue(
                        key.name,
                        EncodingError.Context(
                            codingPath: encoder.codingPath,
                            debugDescription: "Two member names are the same Swift String: \(key.name)"
                        )
                    )
                }
            }
            try container.encode(byName)
        }
    }
}

extension JSONValue {
    /// Encodes `value` and parses the result into a ``JSONValue``.
    ///
    /// The typed emit helpers that the `@SlimBridgeModule` macro generates
    /// (issue #54) use it to turn an event payload into the `data` of
    /// ``Bridge/emit(_:data:)``, which takes a ``JSONValue``. The encoding
    /// matches the typed `register` and `call` overloads: `JSONEncoder` with
    /// no escaped slashes. ``Bridge/emit(_:data:)`` validates the value it
    /// receives, so an event whose payload holds a number that is not valid
    /// JSON number text is still refused there.
    ///
    /// - Throws: a ``BridgeError`` with -32603 (Internal error) when `value`
    ///   cannot be encoded, as a `JSONEncoder` that throws does.
    public static func encode<T: Encodable>(_ value: T) throws -> JSONValue {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let text: String
        do {
            text = String(decoding: try encoder.encode(value), as: UTF8.self)
        } catch {
            throw BridgeError(code: ErrorCode.internalError, message: "Could not encode the value as JSON")
        }
        do {
            return try JSONParser.parse(text)
        } catch {
            // `JSONEncoder` only writes valid JSON text, so this cannot
            // happen; keep it an internal error rather than a crash.
            throw BridgeError(code: ErrorCode.internalError, message: "Could not encode the value as JSON")
        }
    }
}
