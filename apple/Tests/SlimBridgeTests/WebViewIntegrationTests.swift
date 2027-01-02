#if os(macOS)
import Foundation
import WebKit
import XCTest
import os
@testable import SlimBridge

/// End-to-end tests with a real WKWebView: the injected shim calls Swift
/// handlers through `SlimBridge.bridge`.
final class WebViewIntegrationTests: XCTestCase {
    struct AddParams: Decodable, Sendable {
        var a: Int
        var b: Int
    }

    /// Waits for navigations to finish.
    @MainActor
    private final class NavigationWaiter: NSObject, WKNavigationDelegate {
        var expectation: XCTestExpectation?
        var error: (any Error)?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            expectation?.fulfill()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            self.error = error
            expectation?.fulfill()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            self.error = error
            expectation?.fulfill()
        }
    }

    private static let html = "<!doctype html><html><head><title>SlimBridge</title></head><body></body></html>"
    private static let baseURL = URL(string: "https://example.com/")!

    /// Quotes, line breaks, a tab, and non-ASCII text (Japanese and an emoji):
    /// it must pass through the page unchanged.
    private static let trickyText = "He said \"hi\", then\nthis line breaks\r\nhere, with a tab:\tthere, 日本語, and an emoji 🎉"

    struct Greeting: Codable, Equatable, Sendable {
        var text: String
        var count: Int
    }

    @MainActor
    private func makeBridge(options: Bridge.Options = Bridge.Options()) throws -> Bridge {
        let bridge = Bridge(options: options)
        try bridge.register("math.add") { (p: AddParams) async throws -> Int in p.a + p.b }
        try bridge.register("app.fail") { () async throws -> Int in
            throw BridgeError(code: 1001, message: "Failed on purpose", data: ["reason": "test"])
        }
        for module in ["app", "camera", "math"] {
            try bridge.setAllowedOrigins(.origins([Self.baseURL.absoluteString]), forModule: module)
        }
        // Delivery is closed by default (spec §12.1). These tests are about
        // the rest of the bridge: allow delivery to any page. The delivery
        // gate's own test sets an allowlist of its own.
        try bridge.setDeliveryAllowedOrigins(.anyOrigin)
        return bridge
    }

    /// Runs `start` and waits until the navigation it begins finishes.
    @MainActor
    private func navigate(_ webView: WKWebView, _ start: (WKWebView) -> Void) async throws {
        // A web view holds its navigation delegate weakly: `waiter` keeps it
        // alive until the navigation finishes.
        let waiter = NavigationWaiter()
        let finished = expectation(description: "navigation finished")
        waiter.expectation = finished
        webView.navigationDelegate = waiter
        start(webView)
        await fulfillment(of: [finished], timeout: 30)
        webView.navigationDelegate = nil
        if let error = waiter.error { throw error }
    }

    @MainActor
    private func load(_ webView: WKWebView, baseURL: URL = WebViewIntegrationTests.baseURL) async throws {
        try await navigate(webView) { $0.loadHTMLString(Self.html, baseURL: baseURL) }
    }

    /// Serves fixed pages for the `slimbridge-test` scheme, so that a test can
    /// load frames from several origins without a network.
    @MainActor
    private final class PageSchemeHandler: NSObject, WKURLSchemeHandler {
        static let scheme = "slimbridge-test"
        let pages: [String: String]

        init(pages: [String: String]) {
            self.pages = pages
        }

        func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
            guard let url = urlSchemeTask.request.url, let html = pages[url.absoluteString] else {
                urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            urlSchemeTask.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: -1, textEncodingName: "utf-8"))
            urlSchemeTask.didReceive(Data(html.utf8))
            urlSchemeTask.didFinish()
        }

        func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
    }

    /// Runs `body` as an async function in the page world and returns its
    /// result, which must be a string.
    @MainActor
    private func evaluate(_ body: String, in webView: WKWebView) async throws -> String? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String?, any Error>) in
            webView.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { result in
                switch result {
                case .success(let value): continuation.resume(returning: value as? String)
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Waits until the core's queue holds `count` messages (spec §13.6), or
    /// fails: an explicit registration signal, so that a test can rely on a
    /// call being queued instead of assuming it after a yield.
    @MainActor
    private func waitForQueued(_ bridge: Bridge, _ count: Int) async {
        let clock = ContinuousClock()
        let limit = clock.now.advanced(by: .seconds(5))
        while bridge.core.queuedMessageCount != count {
            guard clock.now < limit else {
                return XCTFail("The queue holds \(bridge.core.queuedMessageCount) message(s); expected \(count)")
            }
            await Task.yield()
        }
    }

    /// Calls `method` from the page and returns the result, or the error
    /// object, as JSON text.
    @MainActor
    private func callFromPage(_ method: String, _ params: String = "undefined", in webView: WKWebView) async throws -> JSONValue? {
        let text = try await evaluate("""
            try {
                const result = await SlimBridge.bridge.call(\(JSONValue.quoted(method)), \(params));
                return JSON.stringify({ result: result === undefined ? null : result });
            } catch (e) {
                const error = { code: e.code, message: e.message };
                if (e.data !== undefined) error.data = e.data;
                return JSON.stringify({ error });
            }
            """, in: webView)
        return try text.map { try JSONParser.parse($0) }
    }

    @MainActor
    func testCallsFromThePage() async throws {
        let bridge = try makeBridge()
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await load(webView)

        let added = try await callFromPage("math.add", "{ a: 1, b: 2 }", in: webView)
        XCTAssertEqual(added, ["result": 3])

        let failed = try await callFromPage("app.fail", in: webView)
        XCTAssertEqual(failed, ["error": ["code": 1001, "message": "Failed on purpose", "data": ["reason": "test"]]])

        let missing = try await callFromPage("camera.zoom", in: webView)
        XCTAssertEqual(missing, ["error": ["code": -32601, "message": "Method not found: camera.zoom"]])

        let invalid = try await callFromPage("math.add", "{ a: 1 }", in: webView)
        XCTAssertEqual(invalid, ["error": ["code": -32602, "message": "Invalid params", "data": ["path": "b"]]])

        let version = try await evaluate("return JSON.stringify(SlimBridge.bridge.protocolVersion)", in: webView)
        XCTAssertEqual(version, "1")
    }

    @MainActor
    func testAnEventRoundTripsThroughThePage() async throws {
        let bridge = try makeBridge()
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await load(webView)

        // The page registers a listener for the event and keeps what it
        // receives; the test reads it back through a JSON round trip.
        _ = try await evaluate("""
            await SlimBridge.bridge.whenConnected();
            SlimBridge.bridge.on('page.changed', (data) => {
                window.pageEvents = (window.pageEvents ?? []).concat([data]);
            });
            return 'registered';
            """, in: webView)

        try bridge.emit("page.changed", data: ["text": .string(Self.trickyText), "count": 3])

        let received = try await evaluate("""
            for (let i = 0; i < 200 && window.pageEvents?.length !== 1; i++) {
                await new Promise((resolve) => setTimeout(resolve, 25));
            }
            return JSON.stringify(window.pageEvents);
            """, in: webView)
        XCTAssertEqual(try received.map { try JSONParser.parse($0) }, [["text": .string(Self.trickyText), "count": 3]])
    }

    @MainActor
    func testACallRoundTripsThroughThePage() async throws {
        let bridge = try makeBridge()
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await load(webView)

        // The page registers methods for the calls; `SlimBridge.bridge.handle`
        // stores them, so the requests find them when the handshake is done.
        _ = try await evaluate("""
            await SlimBridge.bridge.whenConnected();
            SlimBridge.bridge.handle('echo.value', (params) => params);
            SlimBridge.bridge.handle('app.greeting', (params) => ({ text: params.text, count: params.count }));
            return 'registered';
            """, in: webView)

        // The page returns the params unchanged, the tricky text included.
        let echoed = try await bridge.call("echo.value", params: ["text": .string(Self.trickyText)])
        XCTAssertEqual(echoed, ["text": .string(Self.trickyText)])

        // A typed round trip: params encode to the page, the result decodes.
        // The call is made in a task that is cancelled on cleanup and awaited
        // with the shared `awaitSettled`: its timeout is disabled, so a
        // regression that never settles it must fail the test within the test
        // deadline instead of hanging the CI job.
        let expected = Greeting(text: Self.trickyText, count: 3)
        let greetingCall = Task { @MainActor in
            // The annotation picks the `(P: Encodable, R: Decodable)` overload:
            // inside the task, the result type is not inferred from outside.
            let greeting: Greeting = try await bridge.call("app.greeting", params: expected, timeout: .zero)
            return greeting
        }
        defer { greetingCall.cancel() }
        let greeting: Greeting = try await awaitSettled(greetingCall, "the app.greeting call")
        XCTAssertEqual(greeting, expected)
    }

    @MainActor
    func testACallForAnUnregisteredPageMethodIsANotFound() async throws {
        let bridge = try makeBridge()
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await load(webView)
        _ = try await evaluate("await SlimBridge.bridge.whenConnected(); return 'connected';", in: webView)

        // The page registered no such method: it answers -32601, and the
        // call throws the page's error object. The call is made in a task
        // that is cancelled on cleanup and awaited with the shared
        // `awaitSettled`: its timeout is disabled, so a regression that
        // never settles it must fail the test within the test deadline
        // instead of hanging the CI job.
        let zoom = Task { @MainActor in
            try await bridge.call("camera.zoom", params: nil, timeout: .zero)
        }
        defer { zoom.cancel() }
        do {
            _ = try await awaitSettled(zoom, "the not-found call")
            XCTFail("The page should have answered Method not found")
        } catch let error as BridgeError {
            XCTAssertEqual(error, BridgeError(code: ErrorCode.methodNotFound, message: "Method not found: camera.zoom"))
        }
    }

    /// Holds the page's first hello behind `window.__releaseHello()`, so that
    /// a call made right after the page starts is still made while the page's
    /// handshake is incomplete, and the test controls when the hello is
    /// released instead of racing a timer.
    private static let heldHelloSource = """
        (() => {
          const channel = window.webkit.messageHandlers['slimbridge'];
          if (!channel) return;
          const post = channel.postMessage.bind(channel);
          window.__heldHello = null;
          channel.postMessage = (message) => {
            if (typeof message === 'string' && message.indexOf('slimbridge.hello') !== -1) {
              window.__heldHello = message;
            } else {
              post(message);
            }
          };
          window.__releaseHello = () => {
            const message = window.__heldHello;
            if (message === null) return;
            window.__heldHello = null;
            post(message);
          };
          window.__patched = channel.postMessage !== post;
        })();
        """

    private static let handshakePage = """
        <!doctype html><html><head><title>SlimBridge</title></head><body><script>
        SlimBridge.bridge.handle('math.add', (params) => params.a + params.b);
        </script></body></html>
        """

    @MainActor
    func testACallMadeBeforeTheHandshakeWaitsForIt() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addUserScript(
            WKUserScript(source: Self.heldHelloSource, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        let bridge = try makeBridge()
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await navigate(webView) { $0.loadHTMLString(Self.handshakePage, baseURL: Self.baseURL) }

        // The patch took effect, and the hello it holds has not been posted.
        let patched = try await evaluate("return String(window.__patched);", in: webView)
        XCTAssertEqual(patched, "true")
        let state = try await evaluate("return SlimBridge.bridge.state;", in: webView)
        XCTAssertEqual(state, "connecting")

        // The call is made before the page's handshake completes: it waits in
        // the queue, and is sent once the page is known to be connected, so
        // that the page answers it instead of -32004.
        let params: JSONValue = ["a": 1, "b": 2]
        let call = Task { @MainActor in
            // `as JSONValue` picks the `JSONValue` overload: the void and
            // typed overloads also take `params`.
            try await bridge.call("math.add", params: params, timeout: .seconds(10)) as JSONValue
        }
        XCTAssertFalse(bridge.core.isHandshakeComplete)
        // The call is observed queued before the held hello is released, so
        // the test exercises the queued path instead of racing a timer: the
        // page's handshake cannot complete until the test releases the hello.
        await waitForQueued(bridge, 1)
        _ = try await evaluate("window.__releaseHello(); return 'released';", in: webView)

        let result = try await call.value
        XCTAssertEqual(result, .number("3"))
        let connected = try await evaluate("return SlimBridge.bridge.state;", in: webView)
        XCTAssertEqual(connected, "connected")
    }

    @MainActor
    func testRequestsFromADisallowedOriginAreRefused() async throws {
        let bridge = try makeBridge()
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await load(webView, baseURL: URL(string: "https://evil.example/")!)

        let added = try await callFromPage("math.add", "{ a: 1, b: 2 }", in: webView)
        XCTAssertEqual(added, ["error": ["code": -32000, "message": "Origin not allowed: https://evil.example"]])
        // The page cannot tell registered methods from others.
        let missing = try await callFromPage("camera.zoom", in: webView)
        XCTAssertEqual(missing, ["error": ["code": -32000, "message": "Origin not allowed: https://evil.example"]])
    }

    @MainActor
    func testRequestsFromSubframesAreRefused() async throws {
        // Each frame posts a request straight to the message handler (the
        // shim runs in the main frame only) and passes the reply to the
        // main page.
        func frame(_ label: String) -> String {
            """
            <!doctype html><html><body><script>
            (async () => {
                let reply;
                try {
                    reply = await window.webkit.messageHandlers.slimbridge.postMessage(
                        JSON.stringify({ id: 'frame-1', method: 'math.add', params: { a: 1, b: 2 } }));
                } catch (e) {
                    reply = 'postMessage failed: ' + e;
                }
                parent.postMessage({ label: '\(label)', reply: reply === undefined ? null : reply }, '*');
            })();
            </script></body></html>
            """
        }
        let main = """
            <!doctype html><html><head><script>
            window.frameReplies = {};
            window.addEventListener('message', (e) => { window.frameReplies[e.data.label] = e.data.reply; });
            </script></head><body>
            <iframe src="slimbridge-test://other/frame.html"></iframe>
            <iframe src="slimbridge-test://app/frame.html"></iframe>
            </body></html>
            """
        let handler = PageSchemeHandler(pages: [
            "slimbridge-test://app/": main,
            "slimbridge-test://other/frame.html": frame("crossOrigin"),
            "slimbridge-test://app/frame.html": frame("sameOrigin"),
        ])
        let bridge = try makeBridge()
        try bridge.setAllowedOrigins(.origins(["slimbridge-test://app"]), forModule: "math")
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: PageSchemeHandler.scheme)
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await navigate(webView) { $0.load(URLRequest(url: URL(string: "slimbridge-test://app/")!)) }

        // The main frame's origin is allowed.
        let added = try await callFromPage("math.add", "{ a: 1, b: 2 }", in: webView)
        XCTAssertEqual(added, ["result": 3])

        let text = try await evaluate("""
            for (let i = 0; i < 200 && Object.keys(window.frameReplies).length < 2; i++) {
                await new Promise((resolve) => setTimeout(resolve, 50));
            }
            return JSON.stringify(window.frameReplies);
            """, in: webView)
        let replies = try text.map { try JSONParser.parse($0) }
        let refused = #"{"id":"frame-1","error":{"code":-32000,"message":"Origin not allowed: only the main frame may use the bridge"}}"#
        // A frame from another origin, and even one from the allowed origin,
        // is refused.
        XCTAssertEqual(replies, ["crossOrigin": .string(refused), "sameOrigin": .string(refused)])
        withExtendedLifetime(handler) {}
    }

    @MainActor
    func testCustomSchemeHostsMatchInLowercase() async throws {
        // WebKit reports the host of a custom scheme in lowercase in
        // `frameInfo.securityOrigin`, as it does for http(s): a page at
        // `slimbridge-test://App/` has the origin `slimbridge-test://app`.
        // An entry of either case matches it.
        let handler = PageSchemeHandler(pages: ["slimbridge-test://App/": Self.html])
        let bridge = try makeBridge()
        try bridge.setAllowedOrigins(.origins(["slimbridge-test://App"]), forModule: "math")
        try bridge.setAllowedOrigins(.origins(["slimbridge-test://app"]), forModule: "app")
        try bridge.setAllowedOrigins(.origins(["slimbridge-test://other"]), forModule: "camera")
        try bridge.register("camera.snap") { () async throws -> Int in 1 }
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: PageSchemeHandler.scheme)
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await navigate(webView) { $0.load(URLRequest(url: URL(string: "slimbridge-test://App/")!)) }

        let added = try await callFromPage("math.add", "{ a: 1, b: 2 }", in: webView)
        XCTAssertEqual(added, ["result": 3])

        let failed = try await callFromPage("app.fail", in: webView)
        XCTAssertEqual(failed, ["error": ["code": 1001, "message": "Failed on purpose", "data": ["reason": "test"]]])

        let refused = try await callFromPage("camera.snap", in: webView)
        XCTAssertEqual(refused, ["error": ["code": -32000, "message": "Origin not allowed: slimbridge-test://app"]])
        withExtendedLifetime(handler) {}
    }

    @MainActor
    func testAnExplicitZeroPortIsAnotherOrigin() async throws {
        // `WKSecurityOrigin` reports port 0 both for `slimbridge-test://app`
        // and for `slimbridge-test://app:0`, but WebKit treats them as
        // different origins. A page at the latter must not use the former's
        // allowlist.
        let handler = PageSchemeHandler(pages: ["slimbridge-test://app:0/": Self.html])
        let bridge = try makeBridge()
        try bridge.setAllowedOrigins(.origins(["slimbridge-test://app"]), forModule: "math")
        try bridge.setAllowedOrigins(.anyOrigin, forModule: "app")
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: PageSchemeHandler.scheme)
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await navigate(webView) { $0.load(URLRequest(url: URL(string: "slimbridge-test://app:0/")!)) }

        let refused = try await callFromPage("math.add", "{ a: 1, b: 2 }", in: webView)
        XCTAssertEqual(refused, ["error": ["code": -32000, "message": "Origin not allowed: slimbridge-test://app:0"]])

        // `.anyOrigin` still allows it.
        let failed = try await callFromPage("app.fail", in: webView)
        XCTAssertEqual(failed, ["error": ["code": 1001, "message": "Failed on purpose", "data": ["reason": "test"]]])

        // A blob URL the page creates inherits its origin, and the port is
        // only in the blob URL's inner URL.
        try await navigate(webView) {
            $0.evaluateJavaScript(
                "location.href = URL.createObjectURL(new Blob([document.documentElement.outerHTML], { type: 'text/html' }))",
                completionHandler: nil)
        }
        XCTAssertEqual(webView.url?.scheme, "blob")
        let fromBlob = try await callFromPage("math.add", "{ a: 1, b: 2 }", in: webView)
        XCTAssertEqual(fromBlob, ["error": ["code": -32000, "message": "Origin not allowed: slimbridge-test://app:0"]])
        withExtendedLifetime(handler) {}
    }

    @MainActor
    func testACallFailsWithNotConnectedWhenThePageLosesItsReceiver() async throws {
        let bridge = try makeBridge()
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await load(webView)
        _ = try await evaluate("await SlimBridge.bridge.whenConnected(); return 'connected';", in: webView)

        // The connected page deletes its own receive function.
        let deleted = try await evaluate("delete globalThis.__slimbridgeReceive; return 'deleted';", in: webView)
        XCTAssertEqual(deleted, "deleted")

        // The request is not delivered, so the call fails with Not connected
        // (-32004) instead of waiting for its timeout, or forever with
        // `.zero`. The call is made in a task that is cancelled on cleanup
        // and awaited with the shared `awaitSettled`: if the shim regressed
        // to treating a missing receiver as a successful delivery, no response
        // would arrive and the `.zero` call would never settle on its own, so
        // the bound fails the test within the test deadline instead of hanging
        // the CI job.
        let call = Task { @MainActor in
            try await bridge.call("math.add", params: ["a": 1, "b": 2], timeout: .zero)
        }
        defer { call.cancel() }
        do {
            _ = try await awaitSettled(call, "the not-connected call")
            XCTFail("The call should have failed with Not connected")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.notConnected)
        }
    }

    @MainActor
    func testANewPageRunsANewHandshake() async throws {
        do {
            try await runANewPageHandshakeCycle()
        } catch {
            // A web content process that became unresponsive on CI can make
            // WebKit fail an operation with its internal `InvalidTransition`
            // error (#233), which no SlimBridge or XCTest error produces: log
            // it and retry the whole cycle once, in a fresh web view. Any
            // other error, or a second failure, propagates, so real failures
            // are not masked.
            guard Self.isWebKitInternalFailure(error) else { throw error }
            print("testANewPageRunsANewHandshake: retrying after the WebKit-internal failure: \(error)")
            try await runANewPageHandshakeCycle()
        }
    }

    /// One full cycle of `testANewPageRunsANewHandshake`: a fresh bridge and
    /// web view, then one call on each of three consecutive pages.
    @MainActor
    private func runANewPageHandshakeCycle() async throws {
        let bridge = try makeBridge()
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await load(webView)
        let first = try await callFromPage("math.add", "{ a: 1, b: 2 }", in: webView)
        XCTAssertEqual(first, ["result": 3])

        try await navigate(webView) { $0.reload() }
        let afterReload = try await callFromPage("math.add", "{ a: 2, b: 2 }", in: webView)
        XCTAssertEqual(afterReload, ["result": 4])

        try await load(webView)
        let afterLoad = try await callFromPage("math.add", "{ a: 3, b: 2 }", in: webView)
        XCTAssertEqual(afterLoad, ["result": 5])
    }

    /// Whether `error` is the WebKit-internal failure behind the intermittent
    /// failure of `testANewPageRunsANewHandshake` (#233): WebKit reports
    /// `InvalidTransition { phase: idle, targetPhase: failed(deinit) }` when
    /// an operation fails against a page whose web content process became
    /// unresponsive or was deallocated. The conformance harness documents the
    /// same WebKit unresponsiveness on CI and replaces web views for it
    /// (`ConformanceHarness.loadRetrying`). The match is on the error type
    /// name: the phases in the message can differ, and nothing else this test
    /// can throw produces that name.
    private static func isWebKitInternalFailure(_ error: any Error) -> Bool {
        String(describing: error).contains("InvalidTransition")
    }

    // MARK: - Back/forward cache

    /// Page A of the back/forward tests: it handles `page.echo`, and marks
    /// its JavaScript context, so that a test can tell a page restored from
    /// the back/forward cache from a page loaded again. It records the IDs
    /// of the app's requests that it receives in `window.__requestIds`: the
    /// pings of the connection check are left out, since a page gets one for
    /// each of its hellos, and how many it sends depends on timing. `script`
    /// runs first (for example, the shim, for a page that bundles it).
    private static func restorablePage(script: String = "") -> String {
        """
        <!doctype html><html><head><title>A</title><script>\(script)</script><script>
        window.__restoredMarker = 'kept';
        window.__requestIds = [];
        SlimBridge.bridge.handle('page.echo', (params) => params.text);
        // Records the ID of each request of the app that the page receives.
        const receive = window.__slimbridgeReceive;
        window.__slimbridgeReceive = (message) => {
          const parsed = JSON.parse(message);
          if (typeof parsed.method === 'string' && parsed.method !== 'slimbridge.ping') {
            window.__requestIds.push(parsed.id);
          }
          receive(message);
        };
        </script></head><body></body></html>
        """
    }

    /// Page B of the back/forward tests. With `usesBridge`, it calls the
    /// native side once, so that its handshake completes.
    private static func otherPage(usesBridge: Bool) -> String {
        let script = usesBridge ? "<script>SlimBridge.bridge.call('math.add', { a: 0, b: 0 });</script>" : ""
        return "<!doctype html><html><head><title>B</title>\(script)</head><body></body></html>"
    }

    private static let pageA = URL(string: "slimbridge-test://app/a")!
    private static let pageB = URL(string: "slimbridge-test://app/b")!

    /// Loads page A (unless `loadsA` is false: A is already the loaded
    /// document), then page B, then goes back, and fails unless WebKit
    /// restored the same A document from its back/forward cache (`loadHTMLString` pages are not
    /// kept there, so these tests use the `slimbridge-test` scheme).
    @MainActor
    private func visitAndGoBack(
        _ webView: WKWebView,
        loadsA: Bool = true,
        whileOnA: () async throws -> Void = {},
        whileOnB: (WKWebView) async throws -> Void = { _ in }
    ) async throws {
        if loadsA {
            try await navigate(webView) { $0.load(URLRequest(url: Self.pageA)) }
        }
        let connected = try await evaluate(
            "await SlimBridge.bridge.whenConnected(); return SlimBridge.bridge.state", in: webView)
        XCTAssertEqual(connected, "connected")
        try await whileOnA()
        // Set on the live document, not by the fixture: a reload of A would
        // reset it to the fixture's value.
        _ = try await evaluate("window.__restoredMarker = 'before-back'; return null", in: webView)
        try await navigate(webView) { $0.load(URLRequest(url: Self.pageB)) }
        try await whileOnB(webView)
        try await navigate(webView) { $0.goBack() }
        let marker = try await evaluate("return String(window.__restoredMarker)", in: webView)
        XCTAssertEqual(marker, "before-back", "WebKit did not restore page A from the back/forward cache")
    }

    /// Calls the page's `page.echo` from the native side, in a task that is
    /// cancelled on cleanup, and returns the result.
    @MainActor
    private func echo(_ bridge: Bridge, _ text: String) async throws -> JSONValue {
        let task = Task { @MainActor in
            try await bridge.call("page.echo", params: ["text": .string(text)], timeout: .seconds(10))
        }
        defer { task.cancel() }
        return try await awaitSettled(task, "the echo call")
    }

    @MainActor
    func testAPageRestoredFromTheBackForwardCacheKeepsItsHandshake() async throws {
        // The page bundles the shim itself, and page B does not use the
        // bridge: no hello follows B's page start, so only the restored
        // page's own state can answer A's calls (issue #75).
        let bridge = try makeBridge(options: Bridge.Options(injectsShim: false))
        try bridge.setAllowedOrigins(.origins(["slimbridge-test://app"]), forModule: "math")
        let handler = PageSchemeHandler(pages: [
            Self.pageA.absoluteString: Self.restorablePage(script: Shim.source),
            Self.pageB.absoluteString: Self.otherPage(usesBridge: false),
        ])
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: PageSchemeHandler.scheme)
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await visitAndGoBack(webView, whileOnB: { _ in
            XCTAssertFalse(bridge.core.isHandshakeComplete)
        })

        XCTAssertTrue(bridge.core.isHandshakeComplete)
        let state = try await evaluate("return SlimBridge.bridge.state", in: webView)
        XCTAssertEqual(state, "connected")
        let added = try await callFromPage("math.add", "{ a: 1, b: 2 }", in: webView)
        XCTAssertEqual(added, ["result": 3])
        let echoed = try await echo(bridge, "back")
        XCTAssertEqual(echoed, "back")
    }

    @MainActor
    func testAPageRestoredAfterAnotherHandshakeGetsItsOwnStateBack() async throws {
        // With the injected shim, page B completes its own handshake: the
        // restored page A must not run on B's state.
        let bridge = try makeBridge()
        try bridge.setAllowedOrigins(.origins(["slimbridge-test://app"]), forModule: "math")
        let handler = PageSchemeHandler(pages: [
            Self.pageA.absoluteString: Self.restorablePage(),
            Self.pageB.absoluteString: Self.otherPage(usesBridge: true),
        ])
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: PageSchemeHandler.scheme)
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await visitAndGoBack(webView, whileOnA: {
            // native-1, on page A.
            let echoed = try await self.echo(bridge, "before")
            XCTAssertEqual(echoed, "before")
        }, whileOnB: { webView in
            let connected = try await self.evaluate(
                "await SlimBridge.bridge.whenConnected(); return SlimBridge.bridge.state", in: webView)
            XCTAssertEqual(connected, "connected")
        })

        let added = try await callFromPage("math.add", "{ a: 2, b: 3 }", in: webView)
        XCTAssertEqual(added, ["result": 5])
        let echoed = try await echo(bridge, "restored")
        XCTAssertEqual(echoed, "restored")
        // A's request IDs continue: native-1 is never reused in A (spec §7),
        // as it would be on a state that B's page start reset.
        let ids = try await evaluate("return JSON.stringify(window.__requestIds)", in: webView)
        XCTAssertEqual(ids, #"["native-1","native-2"]"#)
    }

    /// Page A of the late-attach test: it marks its document, and its own
    /// `pageshow` listener, registered before the bridge attaches, calls the
    /// native side as soon as the page is restored from the back/forward
    /// cache. The bridge is created later, in this same document.
    private static let lateAttachPage = """
        <!doctype html><html><head><title>A</title><script>
        window.__restoredMarker = 'kept';
        window.addEventListener('pageshow', (event) => {
          if (!event.persisted) return;
          window.__resumeResult = SlimBridge.bridge.call('math.add', { a: 1, b: 1 }).then(
            (result) => JSON.stringify({ result }),
            (e) => JSON.stringify({ error: { code: e.code, message: e.message } }));
        });
        </script></head><body></body></html>
        """

    @MainActor
    func testALoadedPageTheBridgeAttachedToIsRestoredWithItsState() async throws {
        let handler = PageSchemeHandler(pages: [
            Self.pageA.absoluteString: Self.lateAttachPage,
            Self.pageB.absoluteString: Self.otherPage(usesBridge: false),
        ])
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: PageSchemeHandler.scheme)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await navigate(webView) { $0.load(URLRequest(url: Self.pageA)) }
        // The bridge attaches after the page loaded, and the page creates its
        // JS bridge only then, in the same document: the page start script
        // never ran in it, so only the `attach` script gives it a token.
        let bridge = try makeBridge(options: Bridge.Options(injectsShim: false))
        try bridge.setAllowedOrigins(.origins(["slimbridge-test://app"]), forModule: "math")
        bridge.attach(to: webView)
        _ = try await webView.evaluateJavaScript(Shim.source + "\n;true", in: nil, contentWorld: .page)
        _ = try await evaluate(
            "SlimBridge.bridge.handle('page.echo', (params) => params.text); return null", in: webView)
        try await visitAndGoBack(webView, loadsA: false)

        // The page's own listener, registered before SlimBridge's, called
        // the native side on the restore, and the call reached the restored
        // page's state. SlimBridge's listener uses the capture phase so that
        // it runs first; WebKit also happens to handle the page-start
        // message before the call today, so this does not tell the phases
        // apart.
        let resumed = try await evaluate("return await window.__resumeResult", in: webView)
        XCTAssertEqual(resumed, #"{"result":2}"#)
        let added = try await callFromPage("math.add", "{ a: 4, b: 5 }", in: webView)
        XCTAssertEqual(added, ["result": 9])
        let echoed = try await echo(bridge, "attached")
        XCTAssertEqual(echoed, "attached")
    }

    /// A stand-in for a view controller that owns a bridge: it holds the
    /// bridge and the web view, and registers a handler whose closure
    /// captures the owner, the way app code often does.
    @MainActor
    private final class BridgeOwner {
        let bridge: Bridge
        let webView: WKWebView
        var calls = 0

        init(bridge: Bridge, webView: WKWebView) throws {
            self.bridge = bridge
            self.webView = webView
            // A weak capture: the helper also holds the bridge strongly, so a
            // strong one would form a cycle that no web view retention could
            // be blamed for (and that the weak proxy cannot break).
            try bridge.register("app.tick") { [weak self] () async throws -> Int in
                guard let self else { return 0 }
                await MainActor.run { self.calls += 1 }
                return await MainActor.run { self.calls }
            }
        }
    }

    @MainActor
    func testTheBridgeAndItsOwnerAreDeallocatedAfterTheWebViewIsReleased() async throws {
        // The configuration is kept alive here, as an app that reuses a
        // configuration keeps it. It must not be enough to keep the bridge,
        // its owner, and the web view alive.
        let configuration = WKWebViewConfiguration()
        weak var weakOwner: BridgeOwner?
        weak var weakBridge: Bridge?
        weak var weakWebView: WKWebView?

        do {
            let bridge = try makeBridge()
            bridge.attach(to: configuration)
            let webView = WKWebView(frame: .zero, configuration: configuration)
            let owner = try BridgeOwner(bridge: bridge, webView: webView)
            weakOwner = owner
            weakBridge = bridge
            weakWebView = webView

            try await load(webView)
            let added = try await callFromPage("math.add", "{ a: 1, b: 2 }", in: webView)
            XCTAssertEqual(added, ["result": 3])
            let ticked = try await callFromPage("app.tick", in: webView)
            XCTAssertEqual(ticked, ["result": 1])
        }
        // The owner, the bridge, and the web view are all released here.

        // WebKit tears the web view down asynchronously; give it time.
        for _ in 0..<500 where weakOwner != nil || weakBridge != nil || weakWebView != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertNil(weakOwner)
        XCTAssertNil(weakBridge)
        XCTAssertNil(weakWebView)
    }

    @MainActor
    func testDetachRemovesTheHandlers() async throws {
        // detach() removes the two named handlers. WebKit has no native API to
        // enumerate the registered handlers, so the page content world is
        // asked for each name. The removal is also asserted behaviorally: a
        // page loaded after the detach finds no handler, its page-start
        // script no-ops, and its shim becomes an unavailable bridge whose
        // calls are refused.
        let handlerTypes = """
            return [typeof window.webkit?.messageHandlers?.slimbridge,
                    typeof window.webkit?.messageHandlers?.__slimbridgePage].join(",")
            """
        let bridge = try makeBridge()
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await load(webView)
        let added = try await callFromPage("math.add", "{ a: 1, b: 2 }", in: webView)
        XCTAssertEqual(added, ["result": 3])
        let attachedTypes = try await evaluate(handlerTypes, in: webView)
        XCTAssertEqual(attachedTypes, "object,object")

        bridge.detach()

        try await load(webView)
        let detachedTypes = try await evaluate(handlerTypes, in: webView)
        XCTAssertEqual(detachedTypes, "undefined,undefined")
        let state = try await evaluate("return SlimBridge.bridge.state", in: webView)
        XCTAssertEqual(state, "unavailable")
        let refused = try await callFromPage("math.add", "{ a: 1, b: 2 }", in: webView)
        XCTAssertEqual(refused, ["error": ["code": -32004, "message": "Not connected: no platform transport was found, so no native side can answer"]])
    }

    /// Holds a handler until the test opens it, and tells the test when the
    /// handler has started.
    private actor HandlerGate {
        private(set) var hasEntered = false
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?

        func enterAndWait() async {
            hasEntered = true
            guard !isOpen else { return }
            await withCheckedContinuation { waiter = $0 }
        }

        func open() {
            isOpen = true
            waiter?.resume()
            waiter = nil
        }
    }

    @MainActor
    func testAReplyThatFinishesAfterADetachDoesNotReachThePage() async throws {
        // WebKit accepted the request before the detach, so its reply
        // callback is still live: the bridge must drop the reply itself. The
        // test posts the request to the handler directly and awaits WebKit's
        // raw reply, so it observes the reply itself instead of racing the
        // page bridge's timeout. A 10-second deadline in the page bounds the
        // wait.
        let gate = HandlerGate()
        let bridge = try makeBridge()
        try bridge.register("app.slow") { () async throws -> Int in
            await gate.enterAndWait()
            return 7
        }
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await load(webView)

        /// Posts `request` to the `slimbridge` handler and keeps WebKit's raw
        /// reply (`null` for no reply) in `window[slot]`.
        func post(_ request: String, into slot: String) async throws {
            _ = try await evaluate("""
                const deadline = new Promise((resolve) => setTimeout(() => resolve("deadline"), 10000));
                const reply = window.webkit.messageHandlers.slimbridge.postMessage(\(JSONValue.quoted(request))).then(
                    (r) => JSON.stringify({ reply: r ?? null }),
                    (e) => JSON.stringify({ rejected: String(e) }));
                window[\(JSONValue.quoted(slot))] = Promise.race([reply, deadline]);
                return "posted";
                """, in: webView)
        }

        // The raw channel answers a request that finishes before any detach.
        try await post(#"{"id":"js-raw-1","method":"math.add","params":{"a":1,"b":2}}"#, into: "__added")
        let added = try await evaluate("return await window.__added", in: webView)
        XCTAssertEqual(added, #"{"reply":"{\"id\":\"js-raw-1\",\"result\":3}"}"#)

        try await post(#"{"id":"js-raw-2","method":"app.slow"}"#, into: "__slow")
        let clock = ContinuousClock()
        let limit = clock.now.advanced(by: .seconds(5))
        while !(await gate.hasEntered) {
            guard clock.now < limit else {
                await gate.open()
                return XCTFail("The app.slow handler never started")
            }
            await Task.yield()
        }

        bridge.detach()
        await gate.open()

        // WebKit's reply for the request arrives, and it carries no response.
        let slow = try await evaluate("return await window.__slow", in: webView)
        XCTAssertEqual(slow, #"{"reply":null}"#)
    }

    @MainActor
    func testAReplacementBridgeServesPagesLoadedAfterItAttaches() async throws {
        // A page connected to a detached bridge does not reconnect to a new
        // one (documented on detach()); the next page it loads does.
        let first = try makeBridge()
        let configuration = WKWebViewConfiguration()
        first.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        try await load(webView)
        let added = try await callFromPage("math.add", "{ a: 1, b: 2 }", in: webView)
        XCTAssertEqual(added, ["result": 3])

        first.detach()
        let second = try makeBridge()
        try second.register("app.replaced") { () async throws -> Int in 2 }
        second.attach(to: webView)

        try await load(webView)
        let replaced = try await callFromPage("app.replaced", in: webView)
        XCTAssertEqual(replaced, ["result": 2])
        // The bridge's scripts stay registered once each.
        let scripts = configuration.userContentController.userScripts
        XCTAssertEqual(scripts.count, Set(scripts.map(\.source)).count)
    }

    @MainActor
    func testAttachesToALoadedPage() async throws {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        try await load(webView)
        let before = try await evaluate("return typeof globalThis.SlimBridge", in: webView)
        XCTAssertEqual(before, "undefined")

        let bridge = try makeBridge()
        bridge.attach(to: webView)
        let connected = try await evaluate("""
            await SlimBridge.bridge.whenConnected();
            return JSON.stringify(await SlimBridge.bridge.call('math.add', { a: 20, b: 22 }));
            """, in: webView)
        XCTAssertEqual(connected, "42")

        // Later pages get the scripts at document start.
        try await load(webView)
        let later = try await callFromPage("math.add", "{ a: 1, b: 1 }", in: webView)
        XCTAssertEqual(later, ["result": 2])
    }

    /// A log of the diagnostics the bridge reports, so that a test can assert
    /// which message path refused a message from a web view other than the
    /// served one.
    @MainActor
    private final class DiagnosticLog {
        var entries: [Diagnostic] = []

        /// The `unexpectedWebView` refusals of page-start messages
        /// (`pageStart: true`) or of messages to the `slimbridge` handler
        /// (`pageStart: false`).
        func refusals(pageStart: Bool) -> Int {
            entries.filter { $0.kind == .unexpectedWebView && $0.message.contains("page-start") == pageStart }.count
        }
    }

    /// Waits until `condition` holds, or fails and returns `false`. It sleeps
    /// between checks, so that the run loop can deliver messages and release
    /// objects in the meantime.
    @MainActor
    private func waitUntil(_ description: String, _ condition: () -> Bool) async throws -> Bool {
        let clock = ContinuousClock()
        let limit = clock.now.advanced(by: .seconds(5))
        while !condition() {
            guard clock.now < limit else {
                XCTFail("Timed out waiting until \(description)")
                return false
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// Loads `view`, a web view created from the bridge's configuration that
    /// the bridge does not serve, and checks that each message path refuses
    /// its messages with its own `unexpectedWebView` diagnostic.
    @MainActor
    private func assertRefused(_ view: WKWebView, log: DiagnosticLog) async throws {
        let start = log.entries.count
        try await load(view)

        // The page start and the page bridge's hello are both refused, each by
        // its own path. Waiting for both keeps them out of the counts below.
        guard try await waitUntil("the page start and the hello are refused", {
            log.refusals(pageStart: true) >= 1 && log.refusals(pageStart: false) >= 1
        }) else { return }
        XCTAssertEqual(log.entries[start...].map(\.kind), Array(repeating: .unexpectedWebView, count: log.entries.count - start))
        let state = try await evaluate("return SlimBridge.bridge.state;", in: view)
        XCTAssertEqual(state, "connecting")

        // A controlled page start is refused by the page-start path alone.
        let pageStarts = log.refusals(pageStart: true)
        let messages = log.refusals(pageStart: false)
        _ = try await evaluate("""
            window.webkit.messageHandlers.\(Shim.pageStartName).postMessage({ kind: 'start', page: 'controlled' });
            return 'posted';
            """, in: view)
        guard try await waitUntil("the controlled page start is refused", {
            log.refusals(pageStart: true) == pageStarts + 1
        }) else { return }
        XCTAssertEqual(log.refusals(pageStart: false), messages)

        // A raw request gets no reply, and the `slimbridge` path reports its
        // own refusal before the reply is returned.
        let refused = try await evaluate("""
            try {
                const result = await window.webkit.messageHandlers.slimbridge.postMessage(
                    JSON.stringify({ id: 'js-raw-1', method: 'math.add', params: { a: 2, b: 2 } }));
                return JSON.stringify({ reply: result ?? null });
            } catch (e) {
                return JSON.stringify({ rejected: String(e) });
            }
            """, in: view)
        XCTAssertEqual(refused, #"{"reply":null}"#)
        XCTAssertEqual(log.refusals(pageStart: false), messages + 1)
        XCTAssertEqual(log.refusals(pageStart: true), pageStarts + 1)
        XCTAssertEqual(log.entries[start...].map(\.kind), Array(repeating: .unexpectedWebView, count: log.entries.count - start))
    }

    @MainActor
    func testAMessageFromASecondWebViewSharingTheConfigurationIsRefused() async throws {
        // A second web view created from the same configuration (a popup, for
        // example) posts to the same handlers: its messages must be refused,
        // without touching the served web view's handshake state, and reported
        // to the diagnostics hook (issue #85).
        let log = DiagnosticLog()
        let bridge = try makeBridge(options: .init(onDiagnostic: { [log] diagnostic in
            log.entries.append(diagnostic)
        }))
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        let first = WKWebView(frame: .zero, configuration: configuration)
        try await load(first)
        _ = try await evaluate("await SlimBridge.bridge.whenConnected(); return 'connected';", in: first)
        let added = try await callFromPage("math.add", "{ a: 1, b: 2 }", in: first)
        XCTAssertEqual(added, ["result": 3])

        let second = WKWebView(frame: .zero, configuration: configuration)
        try await assertRefused(second, log: log)

        // The served web view's handshake is untouched: its calls still work.
        let stillAdded = try await callFromPage("math.add", "{ a: 2, b: 2 }", in: first)
        XCTAssertEqual(stillAdded, ["result": 4])
    }

    @MainActor
    func testAWebViewSharingTheConfigurationIsRefusedAfterTheServedOneIsReleased() async throws {
        // The bridge holds the served web view weakly. Once it is released, a
        // surviving web view that shares its configuration must still be
        // refused instead of being adopted in its place.
        let log = DiagnosticLog()
        let bridge = try makeBridge(options: .init(onDiagnostic: { [log] diagnostic in
            log.entries.append(diagnostic)
        }))
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        weak var released: WKWebView?
        do {
            let first = WKWebView(frame: .zero, configuration: configuration)
            released = first
            try await load(first)
            _ = try await evaluate("await SlimBridge.bridge.whenConnected(); return 'connected';", in: first)
            // The page can have sent a second hello, for the ready signal, and
            // its result and ping can still be on their way: released now, the
            // web view would make them fail, which is reported. The bridge
            // handles this call after every hello, and WebKit runs the
            // evaluation after every delivery made by then.
            let added = try await callFromPage("math.add", "{ a: 1, b: 2 }", in: first)
            XCTAssertEqual(added, ["result": 3])
            _ = try await evaluate("return 'settled';", in: first)
        }
        guard try await waitUntil("the served web view is released", { released == nil }) else { return }

        let second = WKWebView(frame: .zero, configuration: configuration)
        try await assertRefused(second, log: log)
        withExtendedLifetime(bridge) {}
    }

    // MARK: - Delivery origin gate (issue #134)

    /// The page of the delivery tests: it connects, then listens for
    /// `session.changed` and handles `draft.read`, recording the events it
    /// receives in `window.<slot>` and setting `window.<slot>Ready` when it
    /// is set up.
    private static func deliveryPage(slot: String) -> String {
        """
        <!doctype html><html><head><title>SlimBridge</title></head><body><script>
        (async () => {
            await SlimBridge.bridge.whenConnected();
            window.\(slot) = [];
            SlimBridge.bridge.on('session.changed', (data) => {
                window.\(slot).push(data);
            });
            SlimBridge.bridge.handle('draft.read', () => '\(slot)-answer');
            window.\(slot)Ready = true;
        })();
        </script></body></html>
        """
    }

    /// Waits until the page in `slot` is set up (connected, listening, and
    /// handling), and returns whether it became so.
    @MainActor
    private func waitUntilDeliveryPageReady(_ webView: WKWebView, slot: String) async throws -> Bool {
        let ready = try await evaluate("""
            for (let i = 0; i < 200 && window.\(slot)Ready !== true; i++) {
                await new Promise((resolve) => setTimeout(resolve, 25));
            }
            return String(window.\(slot)Ready === true);
            """, in: webView)
        return ready == "true"
    }

    /// Returns the events the page in `slot` received as JSON text, waiting up
    /// to 5 seconds for `count` of them (`"null"` when it received none).
    @MainActor
    private func deliveredEvents(_ webView: WKWebView, slot: String, count: Int = 1) async throws -> String? {
        try await evaluate("""
            for (let i = 0; i < 200 && (window.\(slot)?.length ?? 0) < \(count); i++) {
                await new Promise((resolve) => setTimeout(resolve, 25));
            }
            return JSON.stringify(window.\(slot) ?? null);
            """, in: webView)
    }

    @MainActor
    func testNativeToJsDeliveryIsRefusedAfterNavigationToADisallowedOrigin() async throws {
        // Issue #134: after a navigation to a page from an origin that is not
        // on the delivery allowlist, the app's event does not reach the page
        // and its call fails with -32004, while the page still connects (the
        // handshake is not gated), and the refusals are reported.
        let log = DiagnosticLog()
        let bridge = Bridge(options: .init(onDiagnostic: { [log] diagnostic in
            log.entries.append(diagnostic)
        }))
        try bridge.setAllowedOrigins(.origins(["slimbridge-test://app"]), forModule: "app")
        try bridge.setDeliveryAllowedOrigins(.origins(["slimbridge-test://app"]))
        let handler = PageSchemeHandler(pages: [
            "slimbridge-test://app/": Self.deliveryPage(slot: "appEvents"),
            "slimbridge-test://evil/": Self.deliveryPage(slot: "evilEvents"),
        ])
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: PageSchemeHandler.scheme)
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)

        // The allowed page connects: it receives the event and answers the call.
        try await navigate(webView) { $0.load(URLRequest(url: URL(string: "slimbridge-test://app/")!)) }
        guard try await waitUntilDeliveryPageReady(webView, slot: "appEvents") else {
            return XCTFail("The allowed page did not become ready")
        }
        try bridge.emit("session.changed", data: ["token": "app"])
        let appEvents = try await deliveredEvents(webView, slot: "appEvents")
        XCTAssertEqual(appEvents, #"[{"token":"app"}]"#)
        let answered: JSONValue = try await bridge.call("draft.read", timeout: .seconds(10))
        XCTAssertEqual(answered, "appEvents-answer")

        // A navigation to a page from another origin: it connects like any
        // other page, but the app's messages do not reach it.
        try await navigate(webView) { $0.load(URLRequest(url: URL(string: "slimbridge-test://evil/")!)) }
        guard try await waitUntilDeliveryPageReady(webView, slot: "evilEvents") else {
            return XCTFail("The page from the other origin did not become ready")
        }
        try bridge.emit("session.changed", data: ["token": "evil"])
        // The event is dropped, not delivered: the refusal happens when the
        // event is made, so a short wait is enough for a delivery that must
        // not happen to show up. The wait is on the Swift side: a polling
        // loop in the page would run on timers WebKit throttles in a web view
        // that is not on screen.
        try await Task.sleep(for: .milliseconds(500))
        let evilEvents = try await evaluate("return JSON.stringify(window.evilEvents ?? null);", in: webView)
        XCTAssertEqual(evilEvents, "[]")
        // The call fails with -32004 instead of reaching the page. The call is
        // made in a task that is cancelled on cleanup and awaited with the
        // shared `awaitSettled`, like every await of a call the test expects
        // to settle.
        let call = Task { @MainActor () async throws -> JSONValue in
            try await bridge.call("draft.read", timeout: .seconds(10))
        }
        defer { call.cancel() }
        do {
            let result = try await awaitSettled(call, "the call on the page from the other origin")
            XCTFail("The call should have been refused, but it returned \(result)")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.notConnected)
        }
        // Both refusals are reported to the diagnostics hook.
        XCTAssertEqual(log.entries.filter { $0.kind == .deliveryOriginNotAllowed }.count, 2)

        // A page from the allowed origin, loaded again, receives again.
        try await navigate(webView) { $0.load(URLRequest(url: URL(string: "slimbridge-test://app/")!)) }
        guard try await waitUntilDeliveryPageReady(webView, slot: "appEvents") else {
            return XCTFail("The allowed page did not become ready after the navigation back")
        }
        try bridge.emit("session.changed", data: ["token": "back"])
        let backEvents = try await deliveredEvents(webView, slot: "appEvents")
        XCTAssertEqual(backEvents, #"[{"token":"back"}]"#)
        let answeredAgain: JSONValue = try await bridge.call("draft.read", timeout: .seconds(10))
        XCTAssertEqual(answeredAgain, "appEvents-answer")
        withExtendedLifetime(handler) {}
    }

    // MARK: - Redirects (issue #319)

    // The origin is that of the document the redirect ends at, never that of
    // the URL the navigation started with, as the Windows tests of #57 pin.
    // WKWebView does not follow a redirect from a `WKURLSchemeHandler` (the
    // navigation fails with "Frame load interrupted" instead of committing the
    // target), so the pages are served over real HTTP by `LocalServer`.

    /// The page of the redirect tests: it calls `math.add` as it parses and
    /// records the outcome in `window.__result`, like the Windows sandbox call
    /// page: the call is among the first messages the document sends. It also
    /// listens for `session.changed` and records the events it receives in
    /// `window.__events`, so a test can see whether delivery reached the
    /// document, like the delivery page of #134.
    private static func redirectCallPage() -> String {
        """
        <!doctype html><html><head><title>SlimBridge</title></head><body><script>
        window.__result = null;
        window.__events = [];
        window.__eventsReady = false;
        if (!window.SlimBridge) { window.__result = 'NO SHIM'; } else {
            SlimBridge.bridge.call('math.add', { a: 1, b: 2 }).then(
                result => { window.__result = JSON.stringify({ ok: true, result: result ?? null }); },
                error => { window.__result = 'ERR ' + error.code; });
            (async () => {
                await SlimBridge.bridge.whenConnected();
                SlimBridge.bridge.on('session.changed', (data) => {
                    window.__events.push(data);
                });
                window.__eventsReady = true;
            })();
        }
        </script></head><body></html>
        """
    }

    /// A counter the page-call handler bumps, safe from the handler's executor.
    private final class CallCounter: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<Int>(initialState: 0)

        func increment() {
            lock.withLock { $0 += 1 }
        }

        var count: Int {
            lock.withLock { $0 }
        }
    }

    /// Waits until the redirect page's `window.__result` holds a value, and
    /// returns it (`"null"` when the page never set one).
    @MainActor
    private func redirectPageResult(_ webView: WKWebView) async throws -> String? {
        try await evaluate("""
            for (let i = 0; i < 200 && window.__result === null; i++) {
                await new Promise((resolve) => setTimeout(resolve, 25));
            }
            return String(window.__result);
            """, in: webView)
    }

    /// Waits until the redirect page's event listener is registered, and
    /// returns whether it became so. An event emitted before this is true
    /// could arrive before the listener exists, so a test waits for it first.
    @MainActor
    private func waitUntilRedirectListenerReady(_ webView: WKWebView) async throws -> Bool {
        let ready = try await evaluate("""
            for (let i = 0; i < 200 && window.__eventsReady !== true; i++) {
                await new Promise((resolve) => setTimeout(resolve, 25));
            }
            return String(window.__eventsReady === true);
            """, in: webView)
        return ready == "true"
    }

    @MainActor
    func testARedirectFromAnAllowedOriginDoesNotLendItsOrigin() async throws {
        let log = DiagnosticLog()
        let bridge = Bridge(options: .init(onDiagnostic: { [log] diagnostic in
            log.entries.append(diagnostic)
        }))
        let calls = CallCounter()
        try bridge.register("math.add") { (p: AddParams) async throws -> Int in
            calls.increment()
            return p.a + p.b
        }
        let other = LocalServer(pages: ["/plain.html": .init(body: Self.redirectCallPage())])
        let allowed = LocalServer(pages: ["/redirect": .init(status: 302, location: "\(other.origin)/plain.html")])
        defer {
            allowed.stop()
            other.stop()
        }
        try bridge.setAllowedOrigins(.origins([allowed.origin]), forModule: "math")
        try bridge.setDeliveryAllowedOrigins(.origins([allowed.origin]))
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)

        // The navigation starts at the allowed origin and ends at the other
        // one: the document's origin is the other server's.
        try await navigate(webView) { $0.load(URLRequest(url: URL(string: "\(allowed.origin)/redirect")!)) }
        let result = try await redirectPageResult(webView)
        XCTAssertEqual(result, "ERR -32000")

        // The refusal names the origin the redirect ended at.
        XCTAssertTrue(log.entries.contains {
            $0.kind == .originNotAllowed && $0.message.contains(other.origin)
        })

        // The page listens for the event before it is emitted, so an empty
        // recording below means the delivery was refused, not that the
        // listener was registered too late.
        guard try await waitUntilRedirectListenerReady(webView) else {
            return XCTFail("The redirect page did not become ready to listen")
        }

        // Nor does delivery reach the document: the event is dropped, and the
        // call fails with -32004 without being sent.
        try bridge.emit("session.changed", data: ["token": "redirected"])
        // A short wait is enough for a delivery that must not happen, and the
        // wait is on the Swift side, as in the delivery gate test.
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(log.entries.contains {
            $0.kind == .deliveryOriginNotAllowed && $0.message.contains("(\(other.origin))")
        })
        // The page recorded no event: the gate stopped the delivery before
        // the document, not only after it.
        let events = try await evaluate("return JSON.stringify(window.__events ?? null);", in: webView)
        XCTAssertEqual(events, "[]")
        // The count pins which diagnostics the call itself adds: the event
        // refusal above is already in the log.
        let beforeCall = log.entries.count
        let call = Task { @MainActor () async throws -> JSONValue in
            try await bridge.call("page.greet", timeout: .seconds(10))
        }
        defer { call.cancel() }
        do {
            let answered = try await awaitSettled(call, "the call to the redirected document")
            XCTFail("The call should have been refused, but it returned \(answered)")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.notConnected)
        }
        // The refusal is tied to this call, not to a generic disconnected
        // transport: after it settled, the log holds a new request-specific
        // deliveryOriginNotAllowed naming the origin the redirect ended at,
        // as the Windows redirect test does. The gate reports the refusal
        // before the call resumes, so the entry is already in the log.
        XCTAssertTrue(log.entries[beforeCall...].contains {
            $0.kind == .deliveryOriginNotAllowed
                && $0.message.contains("the request")
                && $0.message.contains("(\(other.origin))")
        })
        // The handler was never invoked.
        XCTAssertEqual(calls.count, 0)
    }

    @MainActor
    func testARedirectToAnAllowedOriginIsServed() async throws {
        let bridge = Bridge(options: Bridge.Options())
        try bridge.register("math.add") { (p: AddParams) async throws -> Int in p.a + p.b }
        let allowed = LocalServer(pages: ["/plain.html": .init(body: Self.redirectCallPage())])
        let other = LocalServer(pages: ["/redirect": .init(status: 302, location: "\(allowed.origin)/plain.html")])
        defer {
            other.stop()
            allowed.stop()
        }
        try bridge.setAllowedOrigins(.origins([allowed.origin]), forModule: "math")
        try bridge.setDeliveryAllowedOrigins(.origins([allowed.origin]))
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)

        // The navigation starts outside the allowlist and ends at the allowed
        // origin: the document is served.
        try await navigate(webView) { $0.load(URLRequest(url: URL(string: "\(other.origin)/redirect")!)) }
        let result = try await redirectPageResult(webView)
        XCTAssertEqual(result, #"{"ok":true,"result":3}"#)

        // Delivery reaches the document too: the page's listener records the
        // event with the payload the app sent, and a handler registered now
        // answers a call from the app.
        guard try await waitUntilRedirectListenerReady(webView) else {
            return XCTFail("The redirect page did not become ready to listen")
        }
        try bridge.emit("session.changed", data: ["token": "served"])
        let events = try await evaluate("""
            for (let i = 0; i < 200 && (window.__events?.length ?? 0) < 1; i++) {
                await new Promise((resolve) => setTimeout(resolve, 25));
            }
            return JSON.stringify(window.__events ?? null);
            """, in: webView)
        XCTAssertEqual(events, #"[{"token":"served"}]"#)
        let registered = try await evaluate("""
            SlimBridge.bridge.handle('page.greet', () => 'hello');
            return 'ok';
            """, in: webView)
        XCTAssertEqual(registered, "ok")
        let answered: JSONValue = try await bridge.call("page.greet", timeout: .seconds(10))
        XCTAssertEqual(answered, "hello")
    }
}
#endif
