#if os(macOS)
import Foundation
import WebKit
import XCTest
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
    private final class NavigationWaiter: NSObject, @preconcurrency WKNavigationDelegate {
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

    @MainActor
    private func makeBridge() throws -> Bridge {
        let bridge = Bridge()
        try bridge.register("math.add") { (p: AddParams) async throws -> Int in p.a + p.b }
        try bridge.register("app.fail") { () async throws -> Int in
            throw BridgeError(code: 1001, message: "Failed on purpose", data: ["reason": "test"])
        }
        for module in ["app", "camera", "math"] {
            try bridge.setAllowedOrigins(.origins([Self.baseURL.absoluteString]), forModule: module)
        }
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
    private final class PageSchemeHandler: NSObject, @preconcurrency WKURLSchemeHandler {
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

        let version = try await evaluate("return JSON.stringify(SlimBridge.bridge.version)", in: webView)
        XCTAssertEqual(version, "1")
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
    func testANewPageRunsANewHandshake() async throws {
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
}
#endif
