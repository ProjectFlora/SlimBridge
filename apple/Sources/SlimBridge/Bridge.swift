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
/// answers the page's requests. A message from a web view other than the one
/// the bridge serves — a second web view created from the same configuration,
/// such as a popup — is dropped and reported to
/// ``Options/onDiagnostic``, without touching the served web view's state,
/// also after the served web view is released: give each web view its own
/// configuration and its own bridge. ``detach()``
/// ends that: it removes the bridge's script message handlers, and a detached
/// bridge cannot be re-attached.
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
///
/// Delivery to the page is denied by default too: ``emit(_:data:)`` and
/// ``call(_:params:timeout:)`` deliver only while the page's main-frame
/// origin is on the delivery allowlist (``setDeliveryAllowedOrigins(_:)``).
/// A refused call fails with -32004 (Not connected), and a refused event
/// is dropped and reported to ``Options/onDiagnostic``.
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
    /// The web view the bridge serves, and the target of its deliveries.
    private weak var webView: WKWebView?
    /// Whether the bridge serves a web view already. It stays `true` after
    /// that web view is released, so that the weak `webView` turning `nil`
    /// never lets another web view take its place.
    private var isBound = false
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
    public func register<P: Decodable & SendableMetatype, R: Encodable & SendableMetatype>(
        _ method: String,
        handler: @escaping @Sendable (P) async throws -> R
    ) throws {
        try core.register(method) { params in
            let decoded = try HandlerCoding.decode(P.self, from: params)
            return try HandlerCoding.encode(try await handler(decoded))
        }
    }

    /// Registers a handler that returns nothing: the page receives `null`.
    public func register<P: Decodable & SendableMetatype>(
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
    public func register<R: Encodable & SendableMetatype>(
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

    // MARK: - Delivery

    /// Sets the origins that native → JS messages are delivered to.
    ///
    /// ``emit(_:data:)`` and ``call(_:params:timeout:)`` deliver to the page
    /// only while the page's main-frame origin is on this allowlist. It is
    /// closed by default: until an allowlist is set, no application-level
    /// message is delivered — a refused call fails with -32004 (Not
    /// connected), and a refused event is dropped and reported to
    /// ``Options/onDiagnostic`` (spec §12.1).
    ///
    /// The check applies where a message is sent: a message queued before the
    /// page's handshake completes is checked when the queue flushes, so an
    /// allowlist set later still covers it, and changing the allowlist
    /// applies to the next message sent. A navigation gives the page a new
    /// origin: messages made for the old page settle or drop as it goes
    /// away, and delivery to the new page follows its own origin.
    ///
    /// The handshake is not subject to it: the result of `slimbridge.hello`
    /// and `slimbridge.ready` are delivered for any origin, so a page of any
    /// origin can complete the handshake and use the modules whose
    /// allowlists allow it. Responses to the page's requests are not gated
    /// either.
    ///
    /// - Throws: ``BridgeRegistrationError/invalidOrigin(_:)`` when an origin
    ///   is not `scheme://host` or `scheme://host:port`. The allowlist does
    ///   not change then.
    public func setDeliveryAllowedOrigins(_ allowed: AllowedOrigins) throws {
        try core.setDeliveryAllowedOrigins(allowed)
    }

    /// Removes the delivery allowlist: no application-level message is
    /// delivered to the page any more, until ``setDeliveryAllowedOrigins(_:)``
    /// sets one.
    ///
    /// - Returns: whether the bridge had a delivery allowlist.
    @discardableResult
    public func removeDeliveryAllowedOrigins() -> Bool {
        core.removeDeliveryAllowedOrigins()
    }

    // MARK: - Sending (native → JS)

    /// Sends an event to the page (spec §6).
    ///
    /// The event is fire and forget: this returns when the event is queued or
    /// handed to the transport, not when the page received it. Events made
    /// before the page's handshake completes wait in the queue and are sent,
    /// in order, right after the hello result (spec §13.6, §13.7).
    ///
    /// The event is delivered only while the page's main-frame origin is on
    /// the delivery allowlist (``setDeliveryAllowedOrigins(_:)``, spec
    /// §12.1), which is closed by default: a refused event is dropped and
    /// reported to ``Options/onDiagnostic`` (`deliveryOriginNotAllowed`).
    ///
    /// - Parameters:
    ///   - event: a valid, non-reserved event name (spec §8).
    ///   - data: the payload. `nil` omits the member; `.null` sends an
    ///     explicit `null` (spec §6).
    ///
    /// - Throws: a ``BridgeValidationError`` when the name is invalid or
    ///   reserved, or when `data` holds a number that is not valid JSON number
    ///   text. A ``BridgeError`` with -32003 (Message too large) when the
    ///   event is over the size limit or nests deeper than the depth limit
    ///   (spec §10.1).
    public func emit(_ event: String, data: JSONValue? = nil) throws {
        try Self.validateName(event)
        if let data {
            guard data.hasValidNumbers else {
                throw BridgeValidationError.invalidData
            }
        }
        try core.emit(event, data: data)
    }

    /// Runs a method the page registered (with `SlimBridge.bridge.handle`),
    /// and returns its result (spec §4, §9.3).
    ///
    /// The request is sent when the page's handshake is complete; calls made
    /// before that wait in the queue and are sent, in order, right after the
    /// hello result (spec §13.6, §13.7).
    ///
    /// - Parameters:
    ///   - method: a valid, non-reserved method name (spec §8).
    ///   - params: the `params` object, or `nil` for none (spec §4). A
    ///     `JSONValue` that is not an object, or that holds a number that is
    ///     not valid JSON number text, is refused.
    ///   - timeout: how long to wait for the response. It runs from when the
    ///     call was made, even while the request is still queued (spec §9.3).
    ///     `nil` uses the 30 second default; `.zero` disables the timeout.
    ///
    /// - Returns: the page's `result`, which may be `null`.
    ///
    /// - Throws: a ``BridgeValidationError`` when the name is invalid or
    ///   reserved, when `params` is not a JSON object, or when `timeout` is
    ///   negative. A ``BridgeError`` with the page's error object, with
    ///   -32003 (Message too large) when the request is over the size limit or
    ///   nests deeper than the depth limit (spec §10.1), -32001 (Timeout) when
    ///   the timeout ends, -32002 (Cancelled) when the
    ///   calling task is cancelled, and -32004 (Not connected) when the page
    ///   goes away, the request was not delivered (spec §9.3, §13.6), the
    ///   page's origin is not on the delivery allowlist
    ///   (``setDeliveryAllowedOrigins(_:)``, spec §12.1), or the bridge is
    ///   detached (``detach()``).
    public func call(
        _ method: String, params: JSONValue? = nil, timeout: Duration? = nil
    ) async throws -> JSONValue {
        try Self.validateName(method)
        try CallCoding.validateTimeout(timeout)
        let params = try CallCoding.encode(JSONValue.self, params: params)
        return try await core.call(method, params: params, timeout: timeout)
    }

    /// Runs a method the page registered, like ``call(_:params:timeout:)``,
    /// encoding `params` as the request's `params` object and decoding the
    /// page's `result` into `R`.
    ///
    /// - Throws: a ``BridgeValidationError/paramsNotAnObject`` when `params`
    ///   encodes to a JSON value that is not an object, a
    ///   ``BridgeValidationError/paramsEncodingFailed(_:)`` when it cannot be
    ///   encoded at all, and a ``BridgeValidationError/invalidResult(_:)``
    ///   when the page's result does not decode into `R` — in addition to the
    ///   errors of ``call(_:params:timeout:)``.
    public func call<P: Encodable, R: Decodable>(
        _ method: String, params: P, timeout: Duration? = nil
    ) async throws -> R {
        try Self.validateName(method)
        try CallCoding.validateTimeout(timeout)
        let params = try CallCoding.encode(P.self, params: params)
        let result = try await core.call(method, params: params, timeout: timeout)
        return try CallCoding.decode(R.self, from: result)
    }

    /// Runs a method the page registered that returns nothing: the page's
    /// `result` is ignored.
    ///
    /// - Throws: as ``call(_:params:timeout:)``, plus a
    ///   ``BridgeValidationError/paramsNotAnObject`` or a
    ///   ``BridgeValidationError/paramsEncodingFailed(_:)`` for `params`.
    public func call<P: Encodable>(
        _ method: String, params: P, timeout: Duration? = nil
    ) async throws {
        try Self.validateName(method)
        try CallCoding.validateTimeout(timeout)
        let params = try CallCoding.encode(P.self, params: params)
        _ = try await core.call(method, params: params, timeout: timeout)
    }

    /// Runs a method the page registered that takes no `params`, and decodes
    /// the page's `result` into `R`.
    ///
    /// - Throws: as ``call(_:params:timeout:)``, plus a
    ///   ``BridgeValidationError/invalidResult(_:)`` when the result does not
    ///   decode into `R`.
    public func call<R: Decodable>(
        _ method: String, timeout: Duration? = nil
    ) async throws -> R {
        try Self.validateName(method)
        try CallCoding.validateTimeout(timeout)
        let result = try await core.call(method, params: nil, timeout: timeout)
        return try CallCoding.decode(R.self, from: result)
    }

    /// Runs a method the page registered that takes no `params` and returns
    /// nothing: the page's `result` is ignored.
    public func call(
        _ method: String, timeout: Duration? = nil
    ) async throws {
        try Self.validateName(method)
        try CallCoding.validateTimeout(timeout)
        _ = try await core.call(method, params: nil, timeout: timeout)
    }

    /// Local validation of a method or event name for the sending side: the
    /// Swift counterpart of the page's `TypeError`s for them (spec §8).
    private static func validateName(_ name: String) throws {
        guard ProtocolRules.isValidName(name) else {
            throw BridgeValidationError.invalidName(name)
        }
        guard !name.hasPrefix(ProtocolRules.reservedPrefix) else {
            throw BridgeValidationError.reservedName(name)
        }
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
        attach(to: webView, sendsReady: true)
    }

    /// Attaches the bridge to a web view that already exists, like
    /// `attach(to:)`, but sends `slimbridge.ready` only when
    /// `sendsReady` is `true`. With `false`, the bridge installs its handlers
    /// and injects the page script and the shim as usual, and the caller
    /// sends ready later with ``sendReady()``.
    ///
    /// For the conformance harness only (conformance/README.md, "Late
    /// attachment"): the native side sends ready once per page, so a harness
    /// holds it back until the page's case transport has subscribed to the
    /// channel. Apps use `attach(to:)`.
    ///
    /// - Precondition: the bridge is not attached yet.
    @_spi(Conformance)
    public func attach(to webView: WKWebView, sendsReady: Bool) {
        self.webView = webView
        isBound = true
        install(into: webView.configuration.userContentController)
        // The core starts with a new page's state, so the loaded page only
        // needs the shim and the ready signal. Resetting here instead could
        // undo a handshake that the shim completed in the meantime. The page
        // script gives the loaded page a token without a reset (`attach`),
        // so that the page gets its own state back when WebKit restores it
        // from the back/forward cache later.
        webView.evaluateJavaScript(Shim.pageScript(firstKind: .attach) + "\n;true", in: nil, in: .page) { [weak self] result in
            guard case .failure(let error) = result else { return }
            MainActor.assumeIsolated {
                self?.core.report(.deliveryError, "Could not inject the page script into the loaded page", error)
            }
        }
        guard options.injectsShim else {
            if sendsReady { sendReady() }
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
                if sendsReady { self.sendReady() }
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
        installDelivery()
    }

    /// The core's delivery transport (native → JS), backed by
    /// `WKWebView.callAsyncJavaScript` in the `.page` content world of the
    /// main frame.
    ///
    /// WebKit runs the jobs in issue order, which is what keeps the hello
    /// result, the queue, and later messages in order on the page (spec
    /// §13.7). The core reports a failed delivery and settles a failed
    /// request with -32004 (spec §13.6).
    private func installDelivery() {
        core.deliver = { [weak self] text, callId, failOnMissingReceiver, completion in
            guard let self, let webView = self.webView else {
                completion(false, NoWebViewError())
                return
            }
            webView.callAsyncJavaScript(
                Shim.deliverSource,
                arguments: [
                    "receiveName": Shim.receiveName,
                    "message": text,
                    "failOnMissingReceiver": failOnMissingReceiver,
                ],
                in: nil,
                in: .page
            ) { result in
                // The completion carries the page generation the message was
                // sent to, so a delivery that outlives its page settles
                // nothing on the new page (spec §7).
                let failure: (any Error)? = if case .failure(let error) = result { error } else { nil }
                MainActor.assumeIsolated {
                    completion(failure == nil, failure)
                }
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
    /// Nothing is sent to the page after a detach. Calls into the page that
    /// are queued or waiting for a response fail with -32004 (Not connected),
    /// and queued events are dropped (reported as `eventDropped`). Later
    /// calls fail with -32004 and later events are dropped without a
    /// diagnostic. A request from the page whose handler is still running
    /// when the bridge detaches gets no reply; the page's bridge treats it as
    /// unanswered.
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
        core.detach()
    }

    // MARK: - Messages

    /// Decides whether a message from `view` may be handled. The first web
    /// view that posts a message is adopted, unless attaching to a web view
    /// named one already. After that, only that web view is accepted, also
    /// once it is released, so that a surviving web view that shares its
    /// configuration never takes its place. A message without a web view is
    /// accepted, as before.
    private func adopt(_ view: WKWebView?) -> Bool {
        guard let view else { return true }
        guard isBound else {
            webView = view
            isBound = true
            return true
        }
        return view === webView
    }

    /// The security origin of `frame`, as the allowlists compare it.
    ///
    /// `WKSecurityOrigin` reports 0 both for an omitted port and for an
    /// explicit `:0`, which WebKit treats as another origin. The frame's
    /// URL tells them apart; an explicit `:0` matches no allowlist entry.
    private func origin(of frame: WKFrameInfo) -> WebOrigin? {
        let security = frame.securityOrigin
        let explicitZeroPort = security.port == 0 && WebOrigin.hasExplicitZeroPort(frame.request.url)
        return WebOrigin(
            scheme: security.`protocol`, host: security.host, port: security.port,
            explicitZeroPort: explicitZeroPort)
    }

    /// Handles a message the page posted to the `slimbridge` handler, and
    /// returns the reply for it, if any.
    fileprivate func receive(_ message: WKScriptMessage) async -> String? {
        guard !isDetached else { return nil }
        // A message from a web view other than the one the bridge serves is
        // refused, without touching the served web view's state: a second web
        // view created from the same configuration (such as a popup) must not
        // take over the handshake state and the delivery target.
        guard adopt(message.webView) else {
            core.report(.unexpectedWebView, "Dropped a message from a web view other than the one the bridge serves")
            return nil
        }
        let frame = message.frameInfo
        let reply = await core.receive(
            message.body,
            isMainFrame: frame.isMainFrame,
            origin: origin(of: frame))
        // A handler can finish after a detach, for a request WebKit accepted
        // before it. Its reply would still reach the page through WebKit's
        // reply callback, so drop it: nothing reaches the page after a
        // detach. The page's bridge treats it as an unanswered request.
        guard !isDetached else { return nil }
        return reply
    }

    /// Handles a message of the page script (``Shim/pageScript(firstKind:)``):
    /// a new page begins, a page is restored from the back/forward cache, or
    /// the page loaded before the bridge attached gets its token.
    fileprivate func pageStart(_ message: WKScriptMessage) {
        guard !isDetached else { return }
        guard message.frameInfo.isMainFrame else {
            core.report(.notMainFrame, "Ignored a page-start message from a frame other than the main frame")
            return
        }
        // A page-start message from a web view other than the one the bridge
        // serves is refused, without touching the served web view's state: a
        // second web view created from the same configuration (such as a
        // popup) must not reset the handshake state.
        guard adopt(message.webView) else {
            core.report(.unexpectedWebView, "Ignored a page-start message from a web view other than the one the bridge serves")
            return
        }
        // The page's origin, recorded with its state: native → JS delivery is
        // checked against it (spec §12.1).
        let pageOrigin = origin(of: message.frameInfo)
        guard let body = message.body as? [String: Any],
              let kind = (body["kind"] as? String).flatMap(Shim.PageMessageKind.init(rawValue:)),
              let token = body["page"] as? String, !token.isEmpty else {
            // Not a message of the page script: start a new page without a
            // token, as for any page start.
            core.report(.invalidMessage, "A page-start message has no valid kind and page token")
            core.startPage(token: nil, origin: pageOrigin)
            sendReady()
            return
        }
        switch kind {
        case .start:
            // Resets the page's handshake and sends `slimbridge.ready` (spec §13.4).
            core.startPage(token: token, origin: pageOrigin)
            sendReady()
        case .restore:
            // The restored page is connected again with its own state. The
            // ready signal is ignored while it is connected (spec §13.5), and
            // makes it send a new hello if it left before connecting.
            if !core.restorePage(token: token, origin: pageOrigin) {
                core.report(.invalidMessage, "A page was restored whose handshake state is not known; it starts a new one")
            }
            sendReady()
        case .attach:
            core.adoptPage(token: token, origin: pageOrigin)
        }
    }

    /// Sends `slimbridge.ready` to the current page (spec §13.4).
    ///
    /// For the conformance harness only: it releases the ready signal that
    /// ``attach(to:sendsReady:)`` held back. The bridge sends ready on its
    /// own at every page start.
    @_spi(Conformance)
    public func sendReady() {
        core.sendReady()
    }
}

/// A delivery the bridge could not hand to the web view, because it knows no
/// web view (it was attached to a configuration that created none yet, or the
/// web view was deallocated).
private struct NoWebViewError: Error, LocalizedError {
    var errorDescription: String? {
        "No web view is known to the bridge"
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

/// Encodes params and decodes results for the `call` overloads: the
/// sending-side counterpart of ``HandlerCoding``.
enum CallCoding {
    /// The `params` object the request carries, or `nil` for no `params`
    /// member (spec §4).
    static func encode<P: Encodable>(_ type: P.Type, params: P?) throws -> JSONValue? {
        guard let params else { return nil }
        // A `JSONValue` params is written as is: encoding it would round
        // numbers that Int64, UInt64, and Double cannot hold exactly.
        if let value = params as? JSONValue {
            guard case .object = value else {
                throw BridgeValidationError.paramsNotAnObject
            }
            guard value.hasValidNumbers else {
                throw BridgeValidationError.paramsEncodingFailed(
                    "The params have a number that is not valid JSON number text")
            }
            return value
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let text: String
        do {
            text = String(decoding: try encoder.encode(params), as: UTF8.self)
        } catch let error as BridgeValidationError {
            // A custom `encode(to:)` may throw its own validation error:
            // keep its case and payload for the caller instead of wrapping it.
            throw error
        } catch {
            // A throwing `encode(to:)` (a `BridgeError` included) fails the
            // call locally: nothing is sent.
            throw BridgeValidationError.paramsEncodingFailed(String(describing: error))
        }
        return try parseEncodedParams(text)
    }

    /// Parses the text `JSONEncoder` wrote for `params` and enforces the
    /// depth limit: a request nested deeper than the limit is refused with
    /// -32003, like the core's request guard does for a `JSONValue`
    /// (spec §10.1). Internal so the mapping can be tested against text
    /// deeper than the limit: current Foundation's `JSONEncoder` refuses
    /// such values with its own, lower nesting limit before the parser ever
    /// sees them.
    static func parseEncodedParams(_ text: String) throws -> JSONValue {
        let value: JSONValue
        do {
            value = try JSONParser.parse(text)
        } catch JSONParseError.tooDeep {
            // The params nest deeper than the depth limit: the page would
            // drop the request, so the call is refused locally with -32003,
            // like the core's request guard does for a `JSONValue`
            // (spec §10.1).
            throw BridgeError(
                code: ErrorCode.messageTooLarge,
                message: "Message too large: the request nests deeper than \(JSONParser.maxDepth) levels")
        } catch {
            throw BridgeValidationError.paramsEncodingFailed(String(describing: error))
        }
        guard case .object = value else {
            throw BridgeValidationError.paramsNotAnObject
        }
        return value
    }

    /// The response's `result`, decoded into the caller's result type.
    static func decode<R: Decodable>(_ type: R.Type, from result: JSONValue) throws -> R {
        // A `JSONValue` result is the parsed value as is: decoding it would
        // round numbers that Int64, UInt64, and Double cannot hold exactly.
        if let result = result as? R {
            return result
        }
        // The same two guards as `HandlerCoding.decode`: a lone-surrogate
        // member name would make the text unparsable by `JSONDecoder`, and
        // two canonically equivalent names would reach it as one member and
        // lose a value.
        if let path = result.firstNameCollisionPath() {
            throw BridgeValidationError.invalidResult(Self.codingPathText(path))
        }
        let text = result.jsonTextReplacingLoneSurrogates
        do {
            return try JSONDecoder().decode(R.self, from: Data(text.utf8))
        } catch let error as DecodingError {
            throw BridgeValidationError.invalidResult(Self.codingPathText(Self.codingPath(of: error)))
        } catch {
            // A custom `init(from:)` rejected the result with its own error.
            throw BridgeValidationError.invalidResult(String(describing: error))
        }
    }

    /// Rejects a negative `timeout`. `nil` (the 30 second default) and
    /// `.zero` (no timeout) are valid (spec §9.3).
    static func validateTimeout(_ timeout: Duration?) throws {
        guard let timeout, timeout < .zero else { return }
        throw BridgeValidationError.invalidTimeout
    }

    /// The path of a `DecodingError`, as `ProtocolRules.invalidParams` writes
    /// it to the page.
    private static func codingPath(of error: DecodingError) -> [any CodingKey] {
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
    private static func codingPathText(_ path: [any CodingKey]) -> String {
        path.map { key in key.intValue.map { String($0) } ?? key.stringValue }.joined(separator: ".")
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
private final class MessageHandler: NSObject, WKScriptMessageHandlerWithReply {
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
private final class PageStartHandler: NSObject, WKScriptMessageHandler {
    weak var bridge: Bridge?

    init(bridge: Bridge) {
        self.bridge = bridge
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        bridge?.pageStart(message)
    }
}

extension JSONValue {
    /// One step of ``firstNameCollisionPath()``, as the write walk's steps.
    private enum CollisionStep {
        /// Visit a value: check it, then queue its children.
        case visit(JSONValue)
        /// Enter a member or element: its key goes on the path, its value is
        /// visited, and then the key comes off again.
        case child(any CodingKey, JSONValue)
        /// Remove the key that a ``child`` step put on the path.
        case popKey
    }

    /// The coding path of the first member whose name, as a Swift `String`,
    /// equals the name of another member of the same object, or `nil` if
    /// there is none. Members are checked in ``Key`` order, so the result
    /// is stable.
    ///
    /// Like ``jsonText``, it walks the value with an explicit stack: typed
    /// handler params are checked off the main actor, on threads whose
    /// stacks are too small for one call per level of a value nested 512
    /// levels deep (spec §10). The stack holds no path of its own: one
    /// mutable path grows and shrinks with the walk, so a value that is
    /// both deep and wide costs no more memory than the walk itself.
    func firstNameCollisionPath() -> [any CodingKey]? {
        var path: [any CodingKey] = []
        var pending: [CollisionStep] = [.visit(self)]
        while let step = pending.popLast() {
            switch step {
            case .popKey:
                path.removeLast()
            case .child(let key, let value):
                path.append(key)
                pending.append(.popKey)
                pending.append(.visit(value))
            case .visit(let value):
                switch value {
                case .null, .bool, .number, .string:
                    continue
                case .array(let elements):
                    // Pushed in reverse, so that they are popped in order.
                    for (index, element) in elements.enumerated().reversed() {
                        pending.append(.child(PathKey(index: index), element))
                    }
                case .object(let members):
                    let keys = members.keys.sorted()
                    var names = Set<String>()
                    // An object's own duplicate names come before its members.
                    if let key = keys.first(where: { !names.insert($0.name).inserted }) {
                        return path + [PathKey(name: key.name)]
                    }
                    for key in keys.reversed() {
                        pending.append(.child(PathKey(name: key.name), members[key]!))
                    }
                }
            }
        }
        return nil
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
