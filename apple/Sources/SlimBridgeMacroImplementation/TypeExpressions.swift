//
// The pure helpers of the module generator (issue #54): the name rules a
// declaration must follow (the compile-time counterpart of `ProtocolRules`),
// the Swift-to-JSON scalar mapping, and the JSON and Swift string escaping
// the generated code and definition file need. No syntax walking lives here.
//

import Foundation

/// The scalar Swift types a method params, result, or event data may use, and
/// the JSON type each maps to (spec/method-definitions.md §8). Every other
/// built-in name — `Date`, `Data`, `JSONValue`, a file-scope type — is
/// unsupported and reported by the caller.
let scalarJSONTypes: [String: String] = [
    "Int": "integer", "Int8": "integer", "Int16": "integer", "Int32": "integer", "Int64": "integer",
    "UInt": "integer", "UInt8": "integer", "UInt16": "integer", "UInt32": "integer", "UInt64": "integer",
    "Double": "number", "Float": "number",
    "String": "string",
    "Bool": "boolean",
]

/// The result type of a method that returns nothing.
let nullTypeExpression = #"{"type":"null"}"#

/// Whether `name` is one lowerCamelCase segment: a lowercase ASCII letter
/// followed by zero or more ASCII letters or digits (the segment rule of
/// protocol §8, which `ProtocolRules.isValidName` applies to whole names).
func isValidNameSegment(_ name: String) -> Bool {
    guard let first = name.unicodeScalars.first,
          ("a"..."z").contains(first) else { return false }
    return name.utf8.allSatisfy { byte in
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}

/// Whether `name` is a `$defs` key: PascalCase, `^[A-Z][A-Za-z0-9]*$`
/// (spec/method-definitions.md §6). A Swift type name that is not PascalCase
/// cannot be referenced from the definition file.
func isValidDefName(_ name: String) -> Bool {
    guard let first = name.unicodeScalars.first,
          ("A"..."Z").contains(first) else { return false }
    return name.utf8.allSatisfy { byte in
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}

/// Whether `text` is the only spelling of its Unicode canonical equivalence
/// class: it is byte-identical to both its NFC and its NFD form. Swift's
/// string equality is canonical equivalence, so a decoder that looks a raw
/// value up with `==` accepts every spelling of the class, and the definition
/// file can name the accepted values exactly only when the class holds one.
/// The comparison is on UTF-8 bytes because `==` itself would call the two
/// canonical forms of one string equal. A value that is not unique — a
/// precomposed character with a decomposed spelling, for one — is accepted
/// under strings the definition file does not list (spec/method-definitions.md
/// §8).
func isCanonicallyUnique(_ text: String) -> Bool {
    let bytes = Array(text.utf8)
    return Array(text.precomposedStringWithCanonicalMapping.utf8) == bytes
        && Array(text.decomposedStringWithCanonicalMapping.utf8) == bytes
}

/// The reserved module of the protocol itself (spec §8).
let reservedModule = "slimbridge"

/// Escapes `text` for inclusion in a JSON string, without the surrounding
/// quotes. Control characters below U+0020 use the two-character escapes or
/// `\uXXXX`; `"` and `\` are escaped; every other code point is written as
/// UTF-8, which JSON allows.
func jsonEscape(_ text: String) -> String {
    var out = ""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        default:
            if scalar.value < 0x20 {
                out += String(format: "\\u%04X", scalar.value)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
    }
    return out
}

/// `text` as a JSON string literal, quotes included.
func jsonString(_ text: String) -> String {
    "\"\(jsonEscape(text))\""
}

/// `text` as a Swift string literal, quotes included, for embedding the
/// definition JSON in generated code. Backslash and quote are escaped; the
/// JSON is a single line, so no newline handling is needed, but a literal
/// carriage return or newline would still be escaped for safety.
func swiftStringLiteral(_ text: String) -> String {
    var out = "\""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        default:
            out.unicodeScalars.append(scalar)
        }
    }
    out += "\""
    return out
}