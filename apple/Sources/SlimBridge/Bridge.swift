//
// The public API of the Apple adapter: connects BridgeCore to a WKWebView.
//

import Foundation
import WebKit

/// The native side of SlimBridge for a `WKWebView` (iOS, iPadOS, macOS).
///
/// Register handlers, allow origins for their modules, then attach the bridge
/// to the web view's configuration before creating the web view (or to a web
/// view that already exists):
///
/// ```swift
/// struct AddParams: Decodable { var a: Int; var b: Int }
///
/// let bridge = Bridge()
/// try bridge.register("math.add") { (p: AddParams) in p.a + p.b }
/// try bridge.setAllowedOrigins(.origins(["https://app.example"]), forModule: "math")
/// bridge.attach(to: configuration)
/// let webView = WKWebView(frame: .zero, configuration: configuration)
/// ```
///
/// The page calls `SlimBridge.bridge.call("math.add", { a: 1, b: 2 })`.
///
/// One bridge serves one web view. It injects the JS shim (unless
/// ``Options/injectsShim`` is `false`), runs the handshake in every page, and
/// answers the page's requests. ``detach()`` ends that: it removes the
/// bridge's script message handlers, and a detached bridge cannot be
/// re-attached.
///
/// Keep a strong reference to the bridge for as long as the web view uses it,
/// for example in a property next to the web view. WebKit holds the bridge
/// only weakly: a bridge that is released stops answering, and the page's
/// bridge never connects. A released bridge also leaves both handler names
/// registered, so call ``detach()`` before releasing it when its
/// configuration will be reused; otherwise attaching the next bridge to that
/// configuration raises an exception in WebKit.
///
/// Access is denied by default: a module (the first segment of a method name)
/// is callable only from the origins on its allowlist
/// (``setAllowedOrigins(_:forModule:)``), and only from the main frame.
/// Requests from other origins and from any subframe get -32000 (Origin not
/// allowed) and never reach a handler.
@MainActor
public final class Bridge {
    /// Options for a ``Bridge``.
    public struct Options {
        /// The size limit for messages, in UTF-8 bytes. At least 1 MiB
        /// (spec §10); the page's bridge should use the same limit.
        public var maxMessageSize: Int
        /// Whether to inject the JS shim into each page. Set it to `false`
        /// for pages that bundle the `slimbridge` npm package themselves.
        /// A reused configuration keeps the shim once injected: a later
        /// bridge with `injectsShim: false` does not remove it.
        public var injectsShim: Bool
        /// Receives protocol problems, such as a malformed message or a
        /// handler that threw. Nothing reported here reaches the page.
        public var onDiagnostic: (@MainActor (Diagnostic) -> Void)?

        public init(
            maxMessageSize: Int = Bridge.defaultMaxMessageSize,
            injectsShim: Bool = true,
            onDiagnostic: (@MainActor (Diagnostic) -> Void)? = nil
        ) {
            self.maxMessageSize = maxMessageSize
            self.injectsShim = injectsShim
            self.onDiagnostic = onDiagnostic
        }
    }

    /// The default size limit: 1 MiB (1,048,576 bytes).
    public nonisolated static let defaultMaxMessageSize = 1_048_576

    /// The protocol versions this package supports (spec §13.2).
    public nonisolated static let protocolVersions: [Int] = ProtocolRules.supportedVersions

    let core: BridgeCore
    private let options: Options
    private var isAttached = false
    private var isDetached = false
    private weak var webView: WKWebView?
    private weak var controller: WKUserContentController?

    /// Creates a bridge. Attach it to a configuration or a web view with
    /// `attach(to:)`.
    ///
    /// - Precondition: `options.maxMessageSize` is at least 1 MiB.
    public init(options: Options = Options()) {
        precondition(
            options.maxMessageSize >= ProtocolRules.minimumMaxMessageSize,
            "SlimBridge: maxMessageSize must be at least \(ProtocolRules.minimumMaxMessageSize) bytes (spec section 10)")
        self.options = options
        core = BridgeCore(maxMessageSize: options.maxMessageSize, onDiagnostic: options.onDiagnostic)
    }

    // MARK: - Handlers

    /// Registers the handler for `method`.
    ///
    /// The page's `params` are decoded into `P`; params that do not decode are
    /// answered with -32602 (Invalid params). The result is encoded as the
    /// response's `result`. Throw a ``BridgeError`` to answer with it; any
    /// other error is answered with -32603 (Internal error), without details,
    /// and reported to ``Options/onDiagnostic``. Any error thrown while
    /// decoding the params, including one from a custom `init(from:)`, is
    /// answered with -32602; any error thrown while encoding the result,
    /// including a ``BridgeError``, is answered with -32603.
    ///
    /// The handler runs off the main actor; hop to it yourself when needed.
    ///
    /// - Throws: ``BridgeRegistrationError`` when the name is not valid, is in
    ///   the reserved `slimbridge` module, or already has a handler.
    public func register<P: Decodable, R: Encodable>(
        _ method: String,
        handler: @escaping @Sendable (P) async throws -> R
    ) throws {
        try core.register(method) { params in
            let decoded = try HandlerCoding.decode(P.self, from: params)
            return try HandlerCoding.encode(try await handler(decoded))
        }
    }

    /// Registers a handler that returns nothing: the page receives `null`.
    public func register<P: Decodable>(
        _ method: String,
        handler: @escaping @Sendable (P) async throws -> Void
    ) throws {
        try core.register(method) { params in
            let decoded = try HandlerCoding.decode(P.self, from: params)
            try await handler(decoded)
            return "null"
        }
    }

    /// Registers a handler that takes no parameters. Any `params` the page
    /// sends are ignored.
    public func register<R: Encodable>(
        _ method: String,
        handler: @escaping @Sendable () async throws -> R
    ) throws {
        try core.register(method) { _ in
            try HandlerCoding.encode(try await handler())
        }
    }

    /// Registers a handler that takes no parameters and returns nothing.
    public func register(
        _ method: String,
        handler: @escaping @Sendable () async throws -> Void
    ) throws {
        try core.register(method) { _ in
            try await handler()
            return "null"
        }
    }

    /// Removes the handler for `method`. Later requests for it get -32601.
    ///
    /// - Returns: whether a handler was registered.
    @discardableResult
    public func unregister(_ method: String) -> Bool {
        core.unregister(method)
    }

    // MARK: - Origins

    /// Sets the origins that may call the methods of `module`, the first
    /// segment of their names (`"math"` for `math.add`). It replaces the
    /// module's previous allowlist and applies to the next request.
    ///
    /// A module without an allowlist is not callable from any origin. Only
    /// the main frame's origin is checked: requests from subframes are always
    /// refused. The `slimbridge` module (the handshake) is not subject to
    /// allowlists.
    ///
    /// - Throws: ``BridgeRegistrationError/invalidModule(_:)`` when `module`
    ///   is not one lowerCamelCase segment,
    ///   ``BridgeRegistrationError/reservedName(_:)`` for `slimbridge`, and
    ///   ``BridgeRegistrationError/invalidOrigin(_:)`` when an origin is not
    ///   `scheme://host` or `scheme://host:port`. The allowlist does not
    ///   change then.
    public func setAllowedOrigins(_ allowed: AllowedOrigins, forModule module: String) throws {
        try core.setAllowedOrigins(allowed, forModule: module)
    }

    /// Removes the allowlist of `module`: no origin may call it anymore.
    ///
    /// - Returns: whether the module had an allowlist.
    @discardableResult
    public func removeAllowedOrigins(forModule module: String) -> Bool {
        core.removeAllowedOrigins(forModule: module)
    }

    // MARK: - Attaching

    /// Attaches the bridge to a configuration, before a web view is created
    /// with it. Every page of that web view gets the bridge.
    ///
    /// The configuration holds the bridge only weakly: keep a strong
    /// reference to the bridge for as long as the web view uses it.
    ///
    /// - Precondition: the bridge is not attached yet.
    public func attach(to configuration: WKWebViewConfiguration) {
        install(into: configuration.userContentController)
    }

    /// Attaches the bridge to a web view that already exists. The page that
    /// is already loaded gets the shim and the ready signal now; later pages
    /// get them at document start.
    ///
    /// The web view holds the bridge only weakly: keep a strong reference to
    /// the bridge for as long as the web view uses it.
    ///
    /// To replace a detached bridge, attach the new one and then load a page.
    /// A page that was connected to the detached bridge stays connected to it
    /// on the JS side and does not connect to the new one.
    ///
    /// - Precondition: the bridge is not attached yet.
    public func attach(to webView: WKWebView) {
        self.webView = webView
        install(into: webView.configuration.userContentController)
        // The core starts with a new page's state, so the loaded page only
        // needs the shim and the ready signal. Resetting here instead could
        // undo a handshake that the shim completed in the meantime.
        guard options.injectsShim else {
            sendReady()
            return
        }
        // `;true` gives the script a result that WebKit can return.
        webView.evaluateJavaScript(Shim.source + "\n;true", in: nil, in: .page) { [weak self] result in
            let failure: (any Error)? = if case .failure(let error) = result { error } else { nil }
            MainActor.assumeIsolated {
                guard let self else { return }
                if let failure {
                    self.core.report(.deliveryError, "Could not inject the shim into the loaded page", failure)
                }
                self.sendReady()
            }
        }
    }

    private func install(into controller: WKUserContentController) {
        precondition(!isAttached, "SlimBridge: a Bridge can be attached only once")
        isAttached = true
        self.controller = controller
        // The handlers hold the bridge weakly: a user content controller that
        // outlives the bridge does not keep it alive.
        controller.addScriptMessageHandler(MessageHandler(bridge: self), contentWorld: .page, name: Shim.channelName)
        controller.add(PageStartHandler(bridge: self), contentWorld: .page, name: Shim.pageStartName)
        // A reused configuration keeps each script once: WebKit refuses a
        // second handler with the same name, so a configuration is reused
        // only after the first bridge detaches, and its scripts stay
        // registered. Skip a script whose source is already registered.
        let registered = Set(controller.userScripts.map(\.source))
        for script in Shim.userScripts(injectsShim: options.injectsShim) {
            if !registered.contains(script.source) {
                controller.addUserScript(script)
            }
        }
    }

    /// Detaches the bridge: removes its script message handlers, so the page's
    /// bridge can no longer reach the native side.
    ///
    /// The two named handlers (`slimbridge` and `__slimbridgePage`) are removed
    /// from the page content world. The bridge's user scripts stay registered:
    /// WebKit has no per-script removal, and removing all user scripts would
    /// also remove the app's own. They are inert instead — the page-start
    /// script no-ops when its handler is gone, and a later page's shim finds
    /// no transport and becomes an unavailable bridge. The app's own handlers
    /// and scripts on the same controller are untouched.
    ///
    /// A detached bridge cannot be re-attached: `attach(to:)` trips its
    /// precondition. Calling `detach()` twice is a no-op. A new bridge
    /// attached to the same web view or configuration reaches only the pages
    /// loaded after it attaches: the page that was connected to the detached
    /// bridge does not reconnect, so load a page after attaching the new one.
    ///
    /// - Precondition: the bridge is attached.
    public func detach() {
        precondition(isAttached, "SlimBridge: detach() requires an attached bridge")
        guard !isDetached else { return }
        isDetached = true
        controller?.removeScriptMessageHandler(forName: Shim.channelName, contentWorld: .page)
        controller?.removeScriptMessageHandler(forName: Shim.pageStartName, contentWorld: .page)
    }

    // MARK: - Messages

    /// Handles a message the page posted to the `slimbridge` handler, and
    /// returns the reply for it, if any.
    fileprivate func receive(_ message: WKScriptMessage) async -> String? {
        guard !isDetached else { return nil }
        if webView == nil, let view = message.webView {
            webView = view
        }
        let frame = message.frameInfo
        let origin = frame.securityOrigin
        // `WKSecurityOrigin` reports 0 both for an omitted port and for an
        // explicit `:0`, which WebKit treats as another origin. The frame's
        // URL tells them apart; an explicit `:0` matches no allowlist entry.
        let explicitZeroPort = origin.port == 0 && WebOrigin.hasExplicitZeroPort(frame.request.url)
        return await core.receive(
            message.body,
            isMainFrame: frame.isMainFrame,
            origin: WebOrigin(
                scheme: origin.`protocol`, host: origin.host, port: origin.port,
                explicitZeroPort: explicitZeroPort))
    }

    /// Handles the page-start message: a new page begins.
    fileprivate func pageStart(_ message: WKScriptMessage) {
        guard !isDetached else { return }
        guard message.frameInfo.isMainFrame else {
            core.report(.notMainFrame, "Ignored a page-start message from a frame other than the main frame")
            return
        }
        if let view = message.webView {
            webView = view
        }
        pageStarted()
    }

    /// Resets the page's handshake and sends `slimbridge.ready` (spec §13.4).
    private func pageStarted() {
        core.resetPage()
        sendReady()
    }

    private func sendReady() {
        deliver(#"{"event":"slimbridge.ready"}"#)
    }

    /// Sends one message to the page's bridge (native → JS).
    func deliver(_ text: String) {
        guard !isDetached else { return }
        guard let webView else {
            core.report(.deliveryError, "Could not deliver a message: no web view is known yet")
            return
        }
        webView.callAsyncJavaScript(
            Shim.deliverSource,
            arguments: ["receiveName": Shim.receiveName, "message": text],
            in: nil,
            in: .page
        ) { [weak self] result in
            let failure: (any Error)? = if case .failure(let error) = result { error } else { nil }
            guard let failure else { return }
            MainActor.assumeIsolated {
                self?.core.report(.deliveryError, "Could not deliver a message to the page", failure)
            }
        }
    }
}

/// Decodes params and encodes results for the typed `register` overloads.
enum HandlerCoding {
    static func decode<P: Decodable>(_ type: P.Type, from params: JSONValue?) throws -> P {
        // An absent `params` is the same as `{}` (spec §4).
        let value = params ?? .object([:])
        // A `JSONValue` handler gets the parsed value as is: decoding it
        // would turn its numbers into Int64, UInt64, or Double.
        if let value = value as? P {
            return value
        }
        // `JSONDecoder` rejects a lone surrogate escape, which a member name
        // may hold: such a name reaches the decoder as U+FFFD instead.
        // Distinct names that become the same Swift `String` that way, or
        // by canonical equivalence (`"\u00e9"` and `"e\u0301"`), would reach the
        // decoder as one member and lose a value, so they are rejected.
        if let path = value.firstNameCollisionPath() {
            throw ProtocolRules.invalidParams(.dataCorrupted(DecodingError.Context(
                codingPath: path, debugDescription: "Distinct member names are the same Swift string")))
        }
        let text = value.jsonTextReplacingLoneSurrogates
        do {
            return try JSONDecoder().decode(P.self, from: Data(text.utf8))
        } catch let error as DecodingError {
            throw ProtocolRules.invalidParams(error)
        } catch {
            // A custom `init(from:)` rejected the params with its own error
            // (a `BridgeError` included): the handler never ran, so this is
            // still -32602, without a coding path.
            throw BridgeError(code: ErrorCode.invalidParams, message: "Invalid params")
        }
    }

    static func encode<R: Encodable>(_ value: R) throws -> String {
        // A `JSONValue` result is written as is: encoding it would round
        // numbers that Int64, UInt64, and Double cannot hold exactly.
        if let value = value as? JSONValue {
            guard value.hasValidNumbers else {
                throw EncodingError.invalidValue(value, EncodingError.Context(
                    codingPath: [], debugDescription: "The result has a number that is not valid JSON number text"))
            }
            return value.jsonText
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        do {
            return String(decoding: try encoder.encode(value), as: UTF8.self)
        } catch {
            // Wrapped so that a `BridgeError` thrown by a custom
            // `encode(to:)` is not sent as the handler's error: the core
            // answers -32603.
            throw ResultEncodingError(underlying: error)
        }
    }
}

/// A handler's result could not be encoded. The core answers -32603.
struct ResultEncodingError: Error {
    let underlying: any Error
}

/// Receives the page's messages on the `slimbridge` channel and replies.
///
/// Holds the bridge weakly, so that a user content controller (or the
/// configuration that owns one) that outlives the bridge does not keep it
/// alive. When the bridge is already released, a request gets no reply, which
/// the page's bridge treats as an unanswered request; nothing more is
/// possible, because a diagnostic would need the very bridge that is gone.
@MainActor
private final class MessageHandler: NSObject, @preconcurrency WKScriptMessageHandlerWithReply {
    weak var bridge: Bridge?

    init(bridge: Bridge) {
        self.bridge = bridge
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
        // Never an error message: a WebKit error string is not a spec error
        // object. A request is answered with its response text; anything
        // else with `nil`, which the page's bridge treats as no reply.
        guard let bridge else { return (nil, nil) }
        let reply = await bridge.receive(message)
        return (reply, nil)
    }
}

/// Receives the page-start message that each page posts before the shim runs.
///
/// Holds the bridge weakly, so that a user content controller (or the
/// configuration that owns one) that outlives the bridge does not keep it
/// alive. When the bridge is already released, the message is ignored.
@MainActor
private final class PageStartHandler: NSObject, @preconcurrency WKScriptMessageHandler {
    weak var bridge: Bridge?

    init(bridge: Bridge) {
        self.bridge = bridge
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        bridge?.pageStart(message)
    }
}

extension JSONValue {
    /// The coding path of the first member whose name, as a Swift `String`,
    /// equals the name of another member of the same object, or `nil` if
    /// there is none. Members are checked in ``Key`` order, so the result
    /// is stable.
    func firstNameCollisionPath() -> [any CodingKey]? {
        switch self {
        case .null, .bool, .number, .string:
            return nil
        case .array(let elements):
            for (index, element) in elements.enumerated() {
                if let path = element.firstNameCollisionPath() {
                    return [PathKey(index: index)] + path
                }
            }
            return nil
        case .object(let members):
            let keys = members.keys.sorted()
            var names = Set<String>()
            for key in keys where !names.insert(key.name).inserted {
                return [PathKey(name: key.name)]
            }
            for key in keys {
                if let path = members[key]!.firstNameCollisionPath() {
                    return [PathKey(name: key.name)] + path
                }
            }
            return nil
        }
    }
}

/// A coding path element for errors that `JSONDecoder` did not raise.
private struct PathKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init(name: String) {
        stringValue = name
        intValue = nil
    }

    init(index: Int) {
        stringValue = String(index)
        intValue = index
    }

    init?(stringValue: String) {
        self.init(name: stringValue)
    }

    init?(intValue: Int) {
        self.init(index: intValue)
    }
}
