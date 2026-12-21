import WebKit
import XCTest
@_spi(Conformance) @testable import SlimBridge

/// The checks the conformance harness (``ConformanceHarness``) applies to
/// what the runner page reports, without a web view.
final class ConformanceHarnessTests: XCTestCase {
    func testIdsMatchWhenEveryCaseHasOneResult() {
        XCTAssertEqual(ConformanceHarness.idProblems(in: ["b/y", "a/x"], expected: ["a/x", "b/y"]), [])
    }

    func testFindsAMissingCaseInANonemptyReport() {
        // The other cases passed: only the id check notices the gap.
        XCTAssertEqual(
            ConformanceHarness.idProblems(in: ["a/x", "c/z"], expected: ["a/x", "b/y", "c/z"]),
            ["b/y: the report has no result for this case"])
    }

    func testFindsDuplicateAndUnknownResults() {
        XCTAssertEqual(
            ConformanceHarness.idProblems(in: ["a/x", "a/x", "b/y", "q/q"], expected: ["a/x", "b/y"]),
            ["a/x: the report has 2 results for this case", "q/q: the report has a result for no known case"])
    }

    func testTheCaseIdsAreTheCaseFiles() {
        let ids = ConformanceHarness.cases().map(\.id)
        XCTAssertFalse(ids.isEmpty, "No case was found in \(ConformanceHarness.casesDirectory.path)")
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertTrue(ids.contains("size/nesting-at-limit"))
    }

    /// A warm-up that fails still gives a report: one failure per case.
    @MainActor
    func testAFailedWarmUpFailsEveryCase() async throws {
        let report = await ConformanceHarness().runSuite(warmUp: {
            throw ConformanceHarness.PageLoadFailed(description: "injected warm-up failure")
        })
        let ids = ConformanceHarness.cases().map(\.id)
        XCTAssertEqual(report.results.map(\.id), ids)
        for result in report.results {
            XCTAssertEqual(result.status, "fail", result.id)
            XCTAssertEqual(result.failureStep, "null", result.id)
            XCTAssertEqual(result.failureMessage, "WebKit did not start: injected warm-up failure", result.id)
        }
        // The report is complete and follows the result schema's shape.
        XCTAssertEqual(ConformanceHarness.idProblems(in: report.results.map(\.id), expected: ids), [])
        guard case .object(let parsed) = try JSONParser.parse(report.text) else {
            return XCTFail("The report is not a JSON object")
        }
        XCTAssertEqual(parsed["results"]?.arrayValue?.count, ids.count)
    }

    /// XCTest prints a thrown error's `localizedDescription`: a page load
    /// failure must carry its description there, not "error 1." (#242).
    @MainActor
    func testAPageLoadFailureDescribesItself() {
        let error: any Error = ConformanceHarness.PageLoadFailed(description: "/warm-up.html did not load: attempt 1: timed out")
        XCTAssertEqual(error.localizedDescription, "/warm-up.html did not load: attempt 1: timed out")
    }

    /// WebKit can report `didFinish` and then the web content process's
    /// termination before the harness polls again: the page is not loaded.
    @MainActor
    func testAPageWhoseProcessTerminatedAfterLoadingIsNotLoaded() async {
        let page = ConformanceHarness().makePage(bridge: Bridge(), attachBeforeLoad: false)
        defer { page.close() }
        page.webView(page.webView, didFinish: nil)
        page.webViewWebContentProcessDidTerminate(page.webView)
        let failure = await page.waitForLoad(until: ContinuousClock().now.advanced(by: .seconds(5)))
        XCTAssertEqual(failure, "The runner page did not load: its web content process terminated")
    }

    func testReadsAReportedState() throws {
        let text = #"""
            {"done":true,"transport":"found","error":null,"startedAt":"2026-01-01T00:00:00Z",
             "results":[{"id":"a/x","status":"fail","message":"m","step":"2","text":"{}"}],
             "fresh":[{"id":"b/y","attach":"afterLoad","attachDelayMs":100,"timeoutMs":3000}]}
            """#
        let state = try ConformanceHarness.parseState(text)
        XCTAssertTrue(state.done)
        XCTAssertEqual(state.results?.map(\.id), ["a/x"])
        XCTAssertEqual(state.results?.first?.failureStep, "2")
        XCTAssertEqual(state.fresh.map(\.id), ["b/y"])
        XCTAssertEqual(state.fresh.first?.attach, "afterLoad")
        XCTAssertEqual(state.fresh.first?.timeoutMs, 3000)
    }

    func testRejectsAResultItCannotRead() {
        // Dropping the entry would lose the case from the report.
        let text = #"{"done":true,"results":[{"id":"a/x","status":"pass","text":"{}"},{"status":"pass","text":"{}"}],"fresh":[]}"#
        XCTAssertThrowsError(try ConformanceHarness.parseState(text)) { error in
            XCTAssertEqual((error as? ConformanceHarness.MalformedState)?.message, "Result 1 of the page has no id, status, or text")
        }
    }

    func testRejectsAFreshEntryItCannotRead() {
        let text = #"{"done":true,"results":[],"fresh":[{"attach":"beforeLoad"}]}"#
        XCTAssertThrowsError(try ConformanceHarness.parseState(text)) { error in
            XCTAssertEqual((error as? ConformanceHarness.MalformedState)?.message, "Fresh entry 0 of the page has no id")
        }
    }
}

/// The bound on the harness's script evaluations, in a real web view.
@MainActor
final class ConformanceHarnessEvaluationTests: XCTestCase {
    func testABoundedEvaluationReturnsTheResult() async throws {
        let webView = try await loadedWebView()
        let clock = ContinuousClock()
        let value = try await ConformanceHarness.evaluate(
            "return 'ok'", in: webView, until: clock.now.advanced(by: .seconds(5)))
        XCTAssertEqual(value, "ok")
    }

    func testAnEvaluationThatNeverSettlesTimesOutAtTheDeadline() async throws {
        let webView = try await loadedWebView()
        let clock = ContinuousClock()
        let started = clock.now
        // The promise never settles, so WebKit never calls the completion
        // handler: what the harness sees from a stalled WebContent process.
        do {
            _ = try await ConformanceHarness.evaluate(
                "return await new Promise(() => {})", in: webView, until: started.advanced(by: .milliseconds(300)))
            XCTFail("An evaluation that never settles returned")
        } catch is ConformanceHarness.EvaluationTimedOut {
        }
        XCTAssertLessThan(clock.now - started, .seconds(5))
    }

    private func loadedWebView() async throws -> WKWebView {
        let webView = WKWebView()
        webView.loadHTMLString("<!doctype html><title>evaluate</title>", baseURL: nil)
        let clock = ContinuousClock()
        let limit = clock.now.advanced(by: .seconds(10))
        while webView.isLoading || webView.url == nil {
            guard clock.now < limit else {
                XCTFail("The page did not load within 10 seconds")
                throw TestBoundExceeded()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return webView
    }
}

#if os(iOS)
/// The harness's pages are shown on iOS, so that WebKit does not suspend
/// them as hidden pages.
@MainActor
final class ConformanceHarnessVisibilityTests: XCTestCase {
    /// Starts WebKit's processes before the first test loads a page (see
    /// ``ConformanceHarness/warmUp()``).
    override func setUp() async throws {
        try await super.setUp()
        try await ConformanceHarness.warmUp()
    }
    func testAHarnessPageIsVisible() async throws {
        let page = ConformanceHarness().makePage(bridge: Bridge(), attachBeforeLoad: false)
        defer { page.close() }
        XCTAssertNotNil(page.webView.window, "The page's web view is in no window")
        page.webView.loadHTMLString("<!doctype html><title>visibility</title>", baseURL: nil)
        let clock = ContinuousClock()
        // A hosted CI iOS simulator has been seen to take over 30 s to launch
        // WebKit's processes (#133), so the page gets the harness's own
        // page-load bound (ConformanceHarness.loadTimeoutMs, conformance/README.md,
        // "Page load") instead of a shorter one.
        let loadDeadline = clock.now.advanced(by: .seconds(60))
        guard await page.waitForLoad(until: loadDeadline) == nil else {
            XCTFail("The page did not load within 60 seconds")
            throw TestBoundExceeded()
        }
        // The evaluation gets its own bound from a loaded page, as every
        // other deadline of the harness does (conformance/README.md, "Page load").
        let state = try await ConformanceHarness.evaluate(
            "return document.visibilityState", in: page.webView,
            until: clock.now.advanced(by: .seconds(30)))
        XCTAssertEqual(state, "visible")
    }
}
#endif
