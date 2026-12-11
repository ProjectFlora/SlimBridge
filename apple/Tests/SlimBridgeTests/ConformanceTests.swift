import Foundation
import WebKit
import XCTest
@_spi(Conformance) @testable import SlimBridge

/// Runs the conformance suite (conformance/README.md) in a real WKWebView
/// against the Apple adapter, and tests the adapter's ready hold that the
/// suite's late-attachment cases need.
///
/// CI runs these tests in the `ci-conformance` workflow, on macOS
/// (`swift test --filter ConformanceTests`) and on an iOS simulator.
final class ConformanceTests: XCTestCase {
    /// The environment variable that names the file to write the report to.
    static let reportPathVariable = "SLIMBRIDGE_CONFORMANCE_REPORT"

    /// Runs every case, writes the report, and fails once per failed case.
    @MainActor
    func testSuite() async throws {
        let harness = ConformanceHarness()
        let report = await harness.runSuite()
        let data = Data(report.text.utf8)

        if let path = ProcessInfo.processInfo.environment[Self.reportPathVariable], !path.isEmpty {
            try data.write(to: URL(fileURLWithPath: path))
        }
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "conformance-report-\(ConformanceHarness.platform).json"
        attachment.lifetime = .keepAlways
        add(attachment)

        XCTAssertFalse(report.results.isEmpty, "The suite ran no case")
        // Every case must have exactly one result: a case that went missing
        // would otherwise pass unnoticed, as the schema allows any subset.
        let expected = ConformanceHarness.cases().map(\.id)
        for problem in ConformanceHarness.idProblems(in: report.results.map(\.id), expected: expected) {
            XCTFail(problem)
        }
        for failure in report.failures {
            let step = failure.failureStep.map { " (step \($0))" } ?? ""
            XCTFail("\(failure.id)\(step): \(failure.failureMessage ?? "failed")")
        }
    }

    // MARK: - Ready hold

    /// A page whose bridge sends nothing until `readyHoldConnect()`
    /// subscribes it to the platform transport, so that its first hello is
    /// lost and only `slimbridge.ready` can make it send another.
    private static let readyHoldPage = """
        <!doctype html>
        <html><head><meta charset="utf-8"><title>Ready hold</title></head><body>
        <script>
        (function () {
          var platform;
          var listener;
          var transport = {
            send: function (text) { return platform ? platform.send(text) : undefined; },
            onMessage: function (newListener) {
              listener = newListener;
              return function () { if (listener === newListener) listener = undefined; };
            },
          };
          window.readyHoldBridge = SlimBridge.createBridge({ transport: transport, idPrefix: 'hold-' });
          window.readyHoldConnect = function () {
            if (platform) return true;
            var found = SlimBridge.detectTransport();
            if (!found) return false;
            found.onMessage(function (text) { if (listener) listener(text); });
            platform = found;
            return true;
          };
        })();
        </script>
        </body></html>
        """

    /// Without the hold, a ready sent before the page's transport subscribes
    /// is lost, and the page never connects. With it, ready is sent after
    /// the transport subscribes, and the page connects.
    @MainActor
    func testReadyHold() async throws {
        // (a) Ready is sent at attach, and has reached the page before the
        // transport subscribes: the bridge stays `connecting`.
        do {
            let (harness, page) = try await loadReadyHoldPage()
            defer { page.close() }
            _ = harness
            let readyDelivered = ReadyFlag()
            page.attach(sendsReady: true)
            guard let deliver = page.bridge.core.deliver else { return XCTFail("The attached bridge has no delivery") }
            page.bridge.core.deliver = { text, callId, failOnMissingReceiver, completion in
                deliver(text, callId, failOnMissingReceiver) { succeeded, error in
                    if text.contains("\"slimbridge.ready\"") { readyDelivered.isSet = true }
                    completion(succeeded, error)
                }
            }
            try await waitUntil("ready is delivered to the page", within: .seconds(5)) { _ in readyDelivered.isSet }
            try await connect(page)
            try await Task.sleep(for: .seconds(1))
            let state = try await ConformanceHarness.evaluate(
                "return window.readyHoldBridge.state", in: page.webView,
                until: ContinuousClock().now.advanced(by: .seconds(5)))
            XCTAssertNotEqual(state, "connected", "A ready sent before the transport subscribed reached the page")
        }

        // (b) Ready is held back until the transport has subscribed: the
        // bridge sends a new hello and connects.
        do {
            let (harness, page) = try await loadReadyHoldPage()
            defer { page.close() }
            _ = harness
            page.attach(sendsReady: false)
            try await connect(page)
            page.bridge.sendReady()
            try await waitUntil("the page's bridge connects", within: .seconds(2)) { deadline in
                try await ConformanceHarness.evaluate(
                    "return window.readyHoldBridge.state", in: page.webView, until: deadline) == "connected"
            }
        }
    }

    /// How long one web view may take to load the ready-hold page before it
    /// is replaced by a new one.
    private static let loadAttemptLimit: Duration = .seconds(30)

    /// How long loading the ready-hold page may take in all, across web views.
    private static let loadLimit: Duration = .seconds(120)

    /// Loads the ready-hold page with the harness's own shim and the bridge
    /// detached, as for an `afterLoad` case.
    ///
    /// On a CI iOS simulator, the first page of the run waits for WebKit's
    /// processes to launch, which has taken over 15 s, and its web content
    /// process has been seen to become unresponsive and never finish the
    /// load, while later web views in the same process load normally. So a
    /// web view that has not loaded the page after `loadAttemptLimit` is
    /// closed and the page is loaded in a new one, within `loadLimit` in all.
    @MainActor
    private func loadReadyHoldPage() async throws -> (ConformanceHarness, ConformanceHarness.Page) {
        let harness = ConformanceHarness(extraPages: ["/ready-hold.html": Self.readyHoldPage])
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: Self.loadLimit)
        var attempt = 0
        while true {
            attempt += 1
            let page = harness.makePage(bridge: Bridge(), attachBeforeLoad: false)
            page.webView.load(URLRequest(url: URL(string: "\(ConformanceHarness.origin)/ready-hold.html")!))
            let attemptDeadline = min(clock.now.advanced(by: Self.loadAttemptLimit), deadline)
            guard let failure = await page.waitForLoad(until: attemptDeadline) else {
                return (harness, page)
            }
            page.close()
            // A navigation failure is not a slow process launch: retrying
            // would hide it.
            guard page.navigationFailure == nil, clock.now < deadline else {
                XCTFail("\(failure) (attempt \(attempt))")
                throw TestBoundExceeded()
            }
        }
    }

    /// Subscribes the page's bridge to the platform transport, once the
    /// attached adapter has made the channel available.
    @MainActor
    private func connect(_ page: ConformanceHarness.Page) async throws {
        try await waitUntil("the page finds the platform transport", within: .seconds(5)) { deadline in
            try await ConformanceHarness.evaluate(
                "return String(window.readyHoldConnect())", in: page.webView, until: deadline) == "true"
        }
    }

    /// A ready-hold poll whose page never answers fails at the poll's
    /// deadline, instead of waiting forever inside the evaluation.
    @MainActor
    func testReadyHoldPollFailsWhenThePageNeverAnswers() async throws {
        let (harness, page) = try await loadReadyHoldPage()
        defer { page.close() }
        _ = harness
        let clock = ContinuousClock()
        let started = clock.now
        // Only the poll's own timeout failure is expected. Any other
        // failure, such as the assertion below when the poll returns, is not.
        let what = "a page that never answers answers"
        let options = XCTExpectedFailure.Options()
        options.issueMatcher = { $0.compactDescription.contains("Timed out waiting until \(what)") }
        XCTExpectFailure("The poll times out: the page never answers", options: options)
        var timedOut = false
        do {
            // The promise never settles, so WebKit never calls the
            // completion handler: what a stalled WebContent process looks like.
            try await waitUntil(what, within: .milliseconds(500)) { deadline in
                try await ConformanceHarness.evaluate(
                    "return await new Promise(() => {})", in: page.webView, until: deadline) == "true"
            }
        } catch is TestBoundExceeded {
            timedOut = true
        }
        XCTAssertTrue(timedOut, "The poll of a page that never answers returned")
        XCTAssertLessThan(clock.now - started, .seconds(5))
    }

    /// Polls `condition` until it holds, and fails after `limit`.
    /// `condition` gets the poll's deadline, to bound its own evaluations:
    /// an evaluation that times out fails the wait like the poll itself.
    @MainActor
    private func waitUntil(
        _ what: String, within limit: Duration,
        file: StaticString = #filePath, line: UInt = #line,
        _ condition: (ContinuousClock.Instant) async throws -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: limit)
        while true {
            do {
                if try await condition(deadline) { return }
            } catch is ConformanceHarness.EvaluationTimedOut {
                // The deadline has passed: fail below.
            }
            guard clock.now < deadline else {
                XCTFail("Timed out waiting until \(what)", file: file, line: line)
                throw TestBoundExceeded()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

@MainActor
private final class ReadyFlag {
    var isSet = false
}
