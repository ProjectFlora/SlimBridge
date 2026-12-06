//
// The protocol engine of the Apple adapter, without WebKit: it takes the text
// of a message from the page and returns the text of the reply, if any.
// `Bridge` connects it to WKWebView; the tests drive it directly.
//

import Foundation

@MainActor
final class BridgeCore {
    /// A type-erased handler: takes `params` (absent is `nil`) and returns
    /// the JSON text of the result. Throws a ``BridgeError`` to answer with it.
    typealias Handler = @Sendable (JSONValue?) async throws -> String

    /// The state of the current page (spec §13.4).
    private struct PageState {
        /// The version fixed by the first hello result; `nil` until the
        /// handshake is complete.
        var version: Int?
    }

    /// What `process` decided for a message.
    private enum Outcome {
        case drop
        case reply(String)
        case dispatch(id: String, handler: Handler, params: JSONValue?)
    }

    let maxMessageSize: Int
    private let onDiagnostic: (@MainActor (Diagnostic) -> Void)?
    private var handlers: [String: Handler] = [:]
    /// The origin allowlist of each module. A module without one is not
    /// callable from any origin.
    private var allowedOrigins: [String: OriginRule] = [:]
    private var page = PageState()

    init(maxMessageSize: Int, onDiagnostic: (@MainActor (Diagnostic) -> Void)?) {
        self.maxMessageSize = maxMessageSize
        self.onDiagnostic = onDiagnostic
    }

    /// Whether the current page's handshake is complete.
    var isHandshakeComplete: Bool { page.version != nil }

    /// The protocol version fixed for the current page, if any.
    var pageVersion: Int? { page.version }

    // MARK: - Registration

    func register(_ method: String, handler: @escaping Handler) throws {
        guard ProtocolRules.isValidName(method) else { throw BridgeRegistrationError.invalidName(method) }
        guard !method.hasPrefix(ProtocolRules.reservedPrefix) else { throw BridgeRegistrationError.reservedName(method) }
        guard handlers[method] == nil else { throw BridgeRegistrationError.alreadyRegistered(method) }
        handlers[method] = handler
    }

    @discardableResult
    func unregister(_ method: String) -> Bool {
        handlers.removeValue(forKey: method) != nil
    }

    // MARK: - Origins

    /// Replaces the origin allowlist of `module`.
    ///
    /// - Throws: ``BridgeRegistrationError`` when the module name is not
    ///   valid, is `slimbridge`, or an origin is not valid. Nothing changes then.
    func setAllowedOrigins(_ allowed: AllowedOrigins, forModule module: String) throws {
        guard ProtocolRules.isValidModuleName(module) else { throw BridgeRegistrationError.invalidModule(module) }
        guard module + "." != ProtocolRules.reservedPrefix else { throw BridgeRegistrationError.reservedName(module) }
        allowedOrigins[module] = try OriginRule(allowed)
    }

    /// Removes the origin allowlist of `module`: no origin may call it.
    @discardableResult
    func removeAllowedOrigins(forModule module: String) -> Bool {
        allowedOrigins.removeValue(forKey: module) != nil
    }

    // MARK: - Pages

    /// Starts a new page: its handshake is not complete (spec §13.4).
    func resetPage() {
        page = PageState()
    }

    // MARK: - Receiving

    /// Handles one message from the page and returns the JSON text of the
    /// response to send back, or `nil` when the message is not answered.
    ///
    /// Everything up to the handler call runs synchronously, so state changes
    /// (such as a hello completing the handshake) follow the order in which
    /// messages arrive.
    ///
    /// - Parameters:
    ///   - body: the message as WebKit delivers it; only a `String` is valid.
    ///   - isMainFrame: whether it came from the main frame.
    ///   - origin: the security origin of the frame it came from, or `nil`
    ///     for an opaque origin.
    func receive(_ body: Any?, isMainFrame: Bool, origin: WebOrigin?) async -> String? {
        switch process(body, isMainFrame: isMainFrame, origin: origin) {
        case .drop:
            return nil
        case .reply(let text):
            return text
        case .dispatch(let id, let handler, let params):
            do {
                let resultText = try await handler(params)
                return finish(ProtocolRules.successResponse(id: id, resultText: resultText), id: id, isError: false)
            } catch let error as BridgeError {
                // `data` is written as is, so a number that is not valid JSON
                // number text would make the whole reply unparsable.
                guard error.data?.hasValidNumbers ?? true else {
                    report(.handlerError, "The handler threw a BridgeError whose data has a number that is not valid JSON number text; answered with -32603", error)
                    return errorResponse(id: id, BridgeError(code: ErrorCode.internalError, message: "Internal error"))
                }
                return errorResponse(id: id, error)
            } catch let error as ResultEncodingError {
                report(.handlerError, "The handler's result could not be encoded; answered with -32603", error.underlying)
                return errorResponse(id: id, BridgeError(code: ErrorCode.internalError, message: "Internal error"))
            } catch {
                report(.handlerError, "The handler threw an error; answered with -32603", error)
                return errorResponse(id: id, BridgeError(code: ErrorCode.internalError, message: "Internal error"))
            }
        }
    }

    /// Applies the rows of spec §11, in order, to one message.
    private func process(_ body: Any?, isMainFrame: Bool, origin: WebOrigin?) -> Outcome {
        guard let text = body as? String else {
            report(.invalidMessage, "Dropped a message that is not a string")
            return .drop
        }
        // Size limit before parsing (spec §10.2).
        let size = text.utf8.count
        guard size <= maxMessageSize else {
            report(.messageTooLarge, "Dropped a message of \(size) bytes; the limit is \(maxMessageSize)")
            return .drop
        }

        let value: JSONValue
        do {
            value = try JSONParser.parse(text)
        } catch JSONParseError.duplicateMember(let name) {
            report(.duplicateMember, "Dropped a message with a duplicate member name: \(name)")
            return .drop
        } catch JSONParseError.tooDeep {
            // Spec §10: deeper than the implementation's limit, dropped like
            // an oversized message. Not a parse error: the text is valid JSON.
            report(.tooDeep, "Dropped a message nested deeper than \(JSONParser.maxDepth) levels")
            return .drop
        } catch {
            report(.parseError, "Dropped a message that is not valid JSON (-32700)", error)
            return .drop
        }
        guard case .object(let message) = value else {
            report(.notAnObject, "Dropped a message whose top-level value is not an object")
            return .drop
        }

        let hasRequestMember = message.keys.contains("method")
        let hasEventMember = message.keys.contains("event")
        let hasResponseMember = message.keys.contains("result") || message.keys.contains("error")

        if hasRequestMember {
            return processRequest(
                message, hasOtherKinds: hasEventMember || hasResponseMember, isMainFrame: isMainFrame, origin: origin)
        }
        if !isMainFrame {
            report(.notMainFrame, "Dropped a message from a frame other than the main frame")
            return .drop
        }
        if hasEventMember {
            processEvent(message, hasOtherKinds: hasResponseMember)
            return .drop
        }
        if hasResponseMember {
            processResponse(message)
            return .drop
        }
        report(.invalidMessage, "Dropped a message that matches no kind")
        return .drop
    }

    private func processRequest(
        _ message: [JSONValue.Key: JSONValue], hasOtherKinds: Bool, isMainFrame: Bool, origin: WebOrigin?
    ) -> Outcome {
        guard case .string(let id)? = message["id"], ProtocolRules.isValidId(id) else {
            report(.missingId, "Dropped a request without a valid id")
            return .drop
        }
        if hasOtherKinds {
            return .reply(errorResponse(id: id, BridgeError(
                code: ErrorCode.invalidMessage, message: "Invalid message: members of several kinds")))
        }
        guard case .string(let method)? = message["method"], ProtocolRules.isValidName(method) else {
            return .reply(errorResponse(id: id, BridgeError(
                code: ErrorCode.invalidMessage, message: "Invalid message: method is not a valid name")))
        }
        let params = message["params"]
        if let params {
            guard case .object = params else {
                return .reply(errorResponse(id: id, BridgeError(
                    code: ErrorCode.invalidParams, message: "Invalid params: params must be an object")))
            }
        }
        // Only the main frame is served, whatever its origin: the page's
        // handshake state belongs to the main frame. Checked before any
        // method lookup (spec §9.2), hello included.
        guard isMainFrame else {
            report(.notMainFrame, "Answered a request from a frame other than the main frame with -32000")
            return .reply(errorResponse(id: id, BridgeError(
                code: ErrorCode.originNotAllowed, message: "Origin not allowed: only the main frame may use the bridge")))
        }
        // The `slimbridge` module is not subject to the allowlist (spec §13.3).
        if method == "slimbridge.hello" {
            return .reply(hello(id: id, params: params))
        }
        guard isHandshakeComplete else {
            return .reply(errorResponse(id: id, BridgeError(
                code: ErrorCode.notConnected, message: "Not connected: the handshake is not complete")))
        }
        let isReserved = method.hasPrefix(ProtocolRules.reservedPrefix)
        let module = String(ProtocolRules.module(of: method))
        // The origin check comes before the method lookup (spec §9.2, §11),
        // so that a disallowed origin cannot learn which methods exist.
        if !isReserved, !(allowedOrigins[module]?.allows(origin) ?? false) {
            let originText = origin?.description ?? "null"
            report(.originNotAllowed, "Answered a request for \(method) from \(originText) with -32000: the origin is not allowed for the module \(module)")
            return .reply(errorResponse(id: id, BridgeError(
                code: ErrorCode.originNotAllowed, message: "Origin not allowed: \(originText)")))
        }
        guard !isReserved, let handler = handlers[method] else {
            return .reply(errorResponse(id: id, BridgeError(
                code: ErrorCode.methodNotFound, message: "Method not found: \(method)")))
        }
        return .dispatch(id: id, handler: handler, params: params)
    }

    /// Answers `slimbridge.hello` (spec §13.3, §13.4).
    private func hello(id: String, params: JSONValue?) -> String {
        guard case .object(let members)? = params,
              case .array(let elements)? = members["versions"],
              let offered = Self.versions(elements) else {
            return errorResponse(id: id, BridgeError(
                code: ErrorCode.invalidParams,
                message: "Invalid params: versions must be a non-empty array of unique positive integers"))
        }
        if let fixed = page.version {
            guard offered.contains(fixed) else {
                return errorResponse(id: id, Self.versionMismatch([fixed]))
            }
            return ProtocolRules.successResponse(id: id, resultText: #"{"version":\#(fixed)}"#)
        }
        guard let version = ProtocolRules.supportedVersions.filter({ offered.contains($0) }).max() else {
            return errorResponse(id: id, Self.versionMismatch(ProtocolRules.supportedVersions))
        }
        page.version = version
        return ProtocolRules.successResponse(id: id, resultText: #"{"version":\#(version)}"#)
    }

    /// The versions in a hello, or `nil` when they are not a non-empty array of
    /// unique integers from 1 to 2147483647.
    private static func versions(_ elements: [JSONValue]) -> Set<Int>? {
        guard !elements.isEmpty else { return nil }
        var versions = Set<Int>()
        for element in elements {
            guard case .number(let text) = element,
                  let version = JSONValue.exactInt32(text), version >= 1,
                  versions.insert(Int(version)).inserted else { return nil }
        }
        return versions
    }

    private static func versionMismatch(_ versions: [Int]) -> BridgeError {
        BridgeError(
            code: ErrorCode.unsupportedProtocolVersion,
            message: "Unsupported protocol version: no version in common",
            data: ["versions": .array(versions.map { .number(String($0)) })])
    }

    private func processEvent(_ message: [JSONValue.Key: JSONValue], hasOtherKinds: Bool) {
        guard !hasOtherKinds, !message.keys.contains("id"),
              case .string(let name)? = message["event"], ProtocolRules.isValidName(name) else {
            report(.invalidMessage, "Dropped an invalid event")
            return
        }
        // `slimbridge.ready` is never sent to the native side: dropped as an
        // event with no listener (spec §13.3).
        if name == "slimbridge.ready" { return }
        guard isHandshakeComplete else {
            report(.receivedBeforeHandshake, "Dropped the event \(name): the handshake is not complete")
            return
        }
        // No native event listeners exist yet, and `slimbridge.*` events never
        // reach the application: dropped silently (spec §6).
    }

    private func processResponse(_ message: [JSONValue.Key: JSONValue]) {
        guard case .string(let id)? = message["id"], ProtocolRules.isValidId(id) else {
            report(.invalidMessage, "Dropped a response without a valid id")
            return
        }
        guard message.keys.contains("result") != message.keys.contains("error") else {
            report(.invalidMessage, "Dropped a response with both result and error")
            return
        }
        if let error = message["error"] {
            guard case .object(let object) = error,
                  case .number(let code)? = object["code"], JSONValue.exactInt32(code) != nil,
                  case .string(_)? = object["message"] else {
                report(.invalidMessage, "Dropped a response with an invalid error object")
                return
            }
        }
        // The native side sends no requests yet, so no response can match one.
        report(.unknownResponse, "Dropped a response that matches no outstanding request: \(id)")
    }

    // MARK: - Responses

    private func errorResponse(id: String, _ error: BridgeError) -> String {
        finish(ProtocolRules.errorResponse(id: id, error: error), id: id, isError: true)
    }

    /// Applies the size limit to an outgoing response (spec §10.1).
    private func finish(_ response: String, id: String, isError: Bool) -> String {
        let size = response.utf8.count
        guard size > maxMessageSize else { return response }
        let what = isError ? "error" : "result"
        report(.responseTooLarge, "The \(what) for \(id) is \(size) bytes; answered with -32003")
        let replacement = BridgeError(
            code: ErrorCode.messageTooLarge,
            message: "Message too large: the \(what) exceeds \(maxMessageSize) bytes")
        return ProtocolRules.errorResponse(id: id, error: replacement)
    }

    func report(_ kind: Diagnostic.Kind, _ message: String, _ error: (any Error)? = nil) {
        onDiagnostic?(Diagnostic(kind: kind, message: message, error: error))
    }
}
