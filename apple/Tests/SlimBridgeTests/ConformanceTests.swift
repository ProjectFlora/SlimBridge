import XCTest
import WebKit

/// Conformance tests for the SlimBridge protocol.
///
/// These tests load the conformance page in a WKWebView, run all cases,
/// and fail on any failing case.
@MainActor
final class ConformanceTests: XCTestCase {
    
    private var webView: WKWebView!
    private var expectation: XCTestExpectation!
    
    override func setUp() {
        super.setUp()
        let configuration = WKWebViewConfiguration()
        webView = WKWebView(frame: .zero, configuration: configuration)
        expectation = expectation(description: "Conformance tests completed")
    }
    
    override func tearDown() {
        webView = nil
        expectation = nil
        super.tearDown()
    }
    
    /// Runs all conformance cases and fails on any failure.
    func testAllCases() {
        // Load the conformance page
        let bundle = Bundle(for: ConformanceTests.self)
        guard let url = bundle.url(forResource: "conformance", withExtension: "html") else {
            XCTFail("Could not find conformance.html in bundle")
            return
        }
        
        let configuration = webView.configuration
        let script = WKUserScript(source: loadRunnerScript(), injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        configuration.userContentController.addUserScript(script)
        
        webView.load(URLRequest(url: url))
        
        // Wait for the page to load
        let delegate = NavigationDelegate()
        delegate.webView = webView
        delegate.expectation = expectation
        webView.navigationDelegate = delegate
        
        // Wait for all cases to complete
        waitForTimeout()
        
        // Check results
        if let result = webView.value(forKey: "conformanceResult") as? [String: Any],
           let passed = result["passed"] as? Bool,
           passed {
            print("✅ All conformance cases passed")
        } else {
            XCTFail("Conformance test failed")
        }
        
        waitForExpectations(timeout: 30)
    }
    
    /// Loads the runner script that collects results.
    private func loadRunnerScript() -> String {
        return """
        window.__clearResults = function() {
            window.__conformanceResults = { cases: [], summary: { total: 0, passed: 0, failed: 0 } };
        };
        window.__collectResult = function(caseName, passed, message) {
            if (!window.__conformanceResults) window.__clearResults();
            window.__conformanceResults.cases.push({ name: caseName, passed: passed, message: message });
            window.__conformanceResults.summary.total++;
            if (passed) window.__conformanceResults.summary.passed++;
            else window.__conformanceResults.summary.failed++;
        };
        """
    }
    
    /// Waits for the specified time interval.
    private func waitForTimeout() {
        let deadline = Date().addingTimeInterval(30)
        RunLoop.current.run(until: deadline)
    }
}

/// Delegates for tracking navigation completion.
private class NavigationDelegate: NSObject, WKNavigationDelegate {
    var webView: WKWebView!
    var expectation: XCTestExpectation?
    
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        expectation?.fulfill()
        expectation = nil
    }
}