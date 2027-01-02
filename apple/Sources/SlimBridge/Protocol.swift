//
// Protocol constants, the error object, and name and ID rules
// (spec/protocol.md).
//

import Foundation

/// The error codes reserved by the protocol (spec §9.2).
///
/// Applications may use any code outside -32768...-32000; positive codes are
/// recommended.
public enum ErrorCode {
    /// The message is not valid JSON. Reported to the diagnostics hook only.
    public static let parseError: Int32 = -32700
    /// The message is JSON but not a valid request.
    public static let invalidMessage: Int32 = -32600
    /// No method with this name is registered.
    public static let methodNotFound: Int32 = -32601
    /// `params` is not an object, or the method rejected the parameters.
    public static let invalidParams: Int32 = -32602
    /// The handler failed.
    public static let internalError: Int32 = -32603
    /// The origin of the web content may not use this method's module.
    public static let originNotAllowed: Int32 = -32000
    /// No response arrived within the caller's timeout (local only).
    public static let timeout: Int32 = -32001
    /// The caller cancelled the request (local only).
    public static let cancelled: Int32 = -32002
    /// A message exceeded the size limit.
    public static let messageTooLarge: Int32 = -32003
    /// The handshake has not completed.
    public static let notConnected: Int32 = -32004
    /// The two sides have no protocol version in common.
    public static let unsupportedProtocolVersion: Int32 = -32005
}

/// An error object (spec §9.1), sent to the web content as the `error` of a
/// response.
///
/// Throw it from a handler to answer with this error. `message` and `data`
/// reach the web content, so they must not contain secrets.
public struct BridgeError: Error, Sendable, Equatable {
    /// What went wrong. Use a code outside -32768...-32000 (positive codes are
    /// recommended) unless the error is one the protocol defines.
    public var code: Int32
    /// A short description for logs. Programs must not parse it.
    public var message: String
    /// Extra information, or `nil` for no `data` member.
    public var data: JSONValue?

    /// Creates an error. `message` and `data` reach the web content, so
    /// they must not contain secrets.
    public init(code: Int32, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    /// The JSON text of the error object.
    var jsonText: String {
        var text = #"{"code":\#(code),"message":\#(JSONValue.quoted(message))"#
        if let data {
            text += #","data":"# + data.jsonText
        }
        return text + "}"
    }
}

/// Why `Bridge.register` refused a method.
public enum BridgeRegistrationError: Error, Sendable, Equatable {
    /// The name does not follow spec §8: two or more lowerCamelCase segments
    /// separated by `.`, at most 128 characters.
    case invalidName(String)
    /// The name is in the `slimbridge` module, which the protocol reserves.
    case reservedName(String)
    /// A handler is already registered for this name.
    case alreadyRegistered(String)
    /// The module name is not one lowerCamelCase segment (spec §8).
    case invalidModule(String)
    /// An allowlist entry is not an origin of the form `scheme://host` or
    /// `scheme://host:port`.
    case invalidOrigin(String)
}

/// Why a `Bridge.call` or `Bridge.emit` was refused before anything was sent.
///
/// These are local validation failures of the caller's own inputs, like the
/// `TypeError`s the `slimbridge` npm package throws for them: they are not
/// protocol errors, so they are not a ``BridgeError``, and nothing reaches
/// the page for them.
public enum BridgeValidationError: Error, Sendable, Equatable {
    /// The method or event name does not follow spec §8: two or more
    /// lowerCamelCase segments separated by `.`, at most 128 characters.
    case invalidName(String)
    /// The name is in the `slimbridge` module, which the protocol reserves
    /// (spec §8).
    case reservedName(String)
    /// The `params` of a `call` are present, but they are not a JSON object
    /// (spec §4).
    case paramsNotAnObject
    /// The `params` of a `call` could not be serialized as JSON. The
    /// associated value describes the failure.
    case paramsEncodingFailed(String)
    /// The `data` of an `emit` holds a number that is not valid JSON number
    /// text, so the event cannot be written as JSON.
    case invalidData
    /// The `timeout` of a `call` is negative. `nil` uses the 30 second
    /// default (spec §9.3) and `.zero` disables the timeout.
    case invalidTimeout
    /// The page answered a `call` with a result that does not decode into
    /// the caller's result type. The associated value is the coding path,
    /// as the handler's -32602 answers with its `data.path`.
    case invalidResult(String)
}

/// Protocol-level rules shared by the core and its API.
enum ProtocolRules {
    /// The protocol versions this package supports (spec §13.2).
    static let supportedVersions: [Int] = [1]

    /// The minimum size limit every implementation accepts (spec §10).
    static let minimumMaxMessageSize = 1_048_576

    /// The default pre-handshake queue size bound (spec §13.6): 16 MiB. The
    /// effective bound is the larger of this and the message size limit, so a
    /// message within the size limit always fits in an empty queue.
    static let defaultQueueSizeLimit = 16 * 1_048_576

    /// How many received messages may wait to be handled (spec §10.2). Their
    /// total size has a bound too, but small messages take more memory than
    /// their size says.
    static let backlogCountLimit = 65_536

    /// The reserved module prefix (spec §8).
    static let reservedPrefix = "slimbridge."

    /// Whether `name` is a valid method or event name (spec §8):
    /// `^[a-z][a-zA-Z0-9]*([.][a-z][a-zA-Z0-9]*)+$`, at most 128 characters.
    static func isValidName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        // Every valid name is ASCII, so bytes and characters count the same.
        guard bytes.count <= 128 else { return false }
        var index = 0
        var segments = 0
        while true {
            guard index < bytes.count, isLowercaseLetter(bytes[index]) else { return false }
            index += 1
            while index < bytes.count, isLetterOrDigit(bytes[index]) { index += 1 }
            segments += 1
            if index == bytes.count { break }
            guard bytes[index] == UInt8(ascii: ".") else { return false }
            index += 1
        }
        return segments >= 2
    }

    /// Whether `module` is a valid module name: the first segment of a valid
    /// method or event name (spec §8).
    static func isValidModuleName(_ module: String) -> Bool {
        !module.contains(".") && isValidName(module + ".a")
    }

    /// The module of a valid method or event name: its first segment.
    static func module(of name: String) -> Substring {
        name.prefix(while: { $0 != "." })
    }

    /// Whether `id` is a valid ID (spec §7): 1 to 64 characters from U+0021 to U+007E.
    static func isValidId(_ id: String) -> Bool {
        let bytes = id.utf8
        guard (1...64).contains(bytes.count) else { return false }
        return bytes.allSatisfy { (0x21...0x7E).contains($0) }
    }

    private static func isLowercaseLetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
    }

    private static func isLetterOrDigit(_ byte: UInt8) -> Bool {
        isLowercaseLetter(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    /// The JSON text of a success response.
    static func successResponse(id: String, resultText: String) -> String {
        #"{"id":\#(JSONValue.quoted(id)),"result":\#(resultText)}"#
    }

    /// The JSON text of an error response.
    static func errorResponse(id: String, error: BridgeError) -> String {
        #"{"id":\#(JSONValue.quoted(id)),"error":\#(error.jsonText)}"#
    }

    /// The coding path of a `DecodingError`: the context's path, plus the
    /// missing key for `.keyNotFound`, and empty for a case this does not
    /// know.
    static func codingPath(of error: DecodingError) -> [any CodingKey] {
        switch error {
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            return context.codingPath
        case .keyNotFound(let key, let context):
            return context.codingPath + [key]
        @unknown default:
            return []
        }
    }

    /// The dot-separated text of a coding path, as the -32602 `data.path`.
    static func pathText(_ path: [any CodingKey]) -> String {
        path.map { key in key.intValue.map { String($0) } ?? key.stringValue }.joined(separator: ".")
    }

    /// The dot-separated text of a `DecodingError`'s coding path, as the
    /// -32602 `data.path`.
    static func pathText(of error: DecodingError) -> String {
        pathText(codingPath(of: error))
    }

    /// The `-32602` error for params that do not decode into the handler's type.
    static func invalidParams(_ error: DecodingError) -> BridgeError {
        BridgeError(code: ErrorCode.invalidParams, message: "Invalid params", data: ["path": .string(pathText(of: error))])
    }

    // MARK: - Outgoing messages (native → JS)

    /// The default call timeout: 30 seconds (spec §9.3).
    static let defaultCallTimeout: Duration = .seconds(30)

    /// The prefix of the IDs the native side generates (spec §7). At most
    /// 7 visible ASCII characters, so every ID stays within the 64 character
    /// limit; the number comes from a per-page counter that is never reused.
    static let requestIdPrefix = "native-"

    /// The JSON text of a request to the page (spec §4). `params` must be
    /// `nil` (absent) or an object.
    static func request(id: String, method: String, params: JSONValue?) -> String {
        var text = #"{"id":\#(JSONValue.quoted(id)),"method":\#(JSONValue.quoted(method))"#
        if let params {
            guard case .object = params else {
                preconditionFailure("params must be nil or an object")
            }
            text += #","params":\#(params.jsonText)"#
        }
        return text + "}"
    }

    /// The JSON text of an event to the page (spec §6). `data` of `nil`
    /// omits the member; any other value, including `.null`, is written.
    static func event(_ name: String, data: JSONValue?) -> String {
        var text = #"{"event":\#(JSONValue.quoted(name))"#
        if let data {
            text += #","data":\#(data.jsonText)"#
        }
        return text + "}"
    }
}
