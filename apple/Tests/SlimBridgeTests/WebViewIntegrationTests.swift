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
    private func load(_ webView: WKWebView) async throws {
        try await navigate(webView) { $0.loadHTMLString(Self.html, baseURL: Self.baseURL) }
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
