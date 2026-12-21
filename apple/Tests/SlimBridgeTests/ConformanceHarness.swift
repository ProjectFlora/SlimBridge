//
// The Apple platform harness of the conformance suite: runs the runner page
// (conformance/runner/) in a real WKWebView, with the Apple adapter and the
// native test API as the native side, and collects the report
// (conformance/README.md, "How the harness reads results").
//

import Foundation
import WebKit
@_spi(Conformance) @testable import SlimBridge

@MainActor
final class ConformanceHarness {
    /// The scheme the runner page is served from. A custom scheme gives the
    /// page a tuple origin (`slimbridge-test://conformance`) for the
    /// allowlist, and keeps the query string for the runner.
    nonisolated static let scheme = "slimbridge-test"
    nonisolated static let host = "conformance"
    nonisolated static let origin = "\(scheme)://\(host)"

    /// The repository root, found from this file's path. The tests read the
    /// repository's own runner files, so no copy can go stale. This also
    /// works on the iOS simulator, which shares the host's file system.
    nonisolated static let repositoryRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // SlimBridgeTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // apple
        .deletingLastPathComponent()

    nonisolated static let runnerDirectory = repositoryRoot.appendingPathComponent("conformance/runner")
    nonisolated static let casesDirectory = repositoryRoot.appendingPathComponent("conformance/cases")

    /// The `platform` of the report.
    nonisolated static let platform: String = {
        #if os(macOS)
        return "apple-macos"
        #elseif targetEnvironment(simulator)
        return "apple-ios-simulator"
        #else
        return "apple-ios"
        #endif
    }()

    /// The harness offers neither `nativeEvents` nor `nativeVersions`: the
    /// Apple adapter has no native event listener and a fixed version list.
    nonisolated static let capabilities: [String] = []

    nonisolated static let implementationName = "SlimBridge Apple adapter"

    private nonisolated static let defaultCaseTimeoutMs = 15000
    private nonisolated static let drainMs = 2000
    private nonisolated static let pollInterval = Duration.milliseconds(50)
    /// How long a page may take to load (conformance/README.md, "Page load").
    nonisolated static let loadTimeoutMs = 60000

    /// One result of the report: its JSON text, as the page wrote it, and
    /// what the test needs to know about it.
    struct CaseResult {
        var id: String
        var status: String
        var failureMessage: String?
        var failureStep: String?
        /// The result's JSON text, written into the report unchanged.
        var text: String
    }

    struct Report {
        var startedAt: String
        var results: [CaseResult]

        /// The report's JSON text, following conformance/schema/result.schema.json.
        var text: String {
            let header: JSONValue = [
                "format": 1,
                "platform": .string(ConformanceHarness.platform),
                "implementation": ["name": .string(ConformanceHarness.implementationName)],
                "protocolVersions": .array(Bridge.protocolVersions.map { .number(String($0)) }),
                "capabilities": .array(ConformanceHarness.capabilities.map { .string($0) }),
                "startedAt": .string(startedAt),
            ]
            // `jsonText` ends the object with `}`: open it again for `results`.
            let headerText = String(header.jsonText.dropLast())
            return headerText + #","results":["# + results.map(\.text).joined(separator: ",") + "]}\n"
        }

        var failures: [CaseResult] { results.filter { $0.status == "fail" } }
    }

    /// A `fresh` entry of the page's state.
    struct FreshEntry {
        var id: String
        var attach: String
        var attachDelayMs: Int
        var timeoutMs: Int
    }

    /// What the harness reads from `globalThis.__slimbridgeConformance`.
    struct PageState {
        var done: Bool
        var transport: String?
        var startedAt: String?
        var results: [CaseResult]?
        var fresh: [FreshEntry]
        var error: String?
    }

    enum PageOutcome {
        case report(PageState)
        case failed(String)
    }

    let schemeHandler: RunnerSchemeHandler
    private let clock = ContinuousClock()

    init(extraPages: [String: String] = [:]) {
        schemeHandler = RunnerSchemeHandler(extraPages: extraPages)
    }

    // MARK: - The suite

    /// Runs every case, as `runSuite` in conformance/reference/harness.ts
    /// does: the shared page first, then one page per `fresh` entry.
    ///
    /// First it runs `warmUp` (by default ``warmUp()``). If WebKit cannot be
    /// started, no page can load: every case fails with `failure.step`
    /// `null`, as for a shared page that did not load, so that the report is
    /// still written.
    func runSuite(warmUp: () async throws -> Void = { try await ConformanceHarness.warmUp() }) async -> Report {
        let baseQuery = "?platform=\(Self.percentEncoded(Self.platform))&capabilities=\(Self.percentEncoded(Self.capabilities.joined(separator: ",")))"
        var report = Report(startedAt: Self.utcNow(), results: [])
        let cases = Self.cases()
        do {
            try await warmUp()
        } catch {
            let message = "WebKit did not start: \(error)"
            report.results = cases.map { Self.failed($0.id, message, durationMs: 0) }
            return report
        }
        let sharedDeadline = cases.reduce(5000) { $0 + $1.timeoutMs + Self.drainMs }

        let shared = await runPage(
            query: baseQuery, attach: "beforeLoad", attachDelayMs: 0,
            deadlineMs: sharedDeadline, attachDeadlineMs: sharedDeadline)
        let sharedState: PageState
        switch shared {
        case .failed(let message):
            report.results = cases.map { Self.failed($0.id, message, durationMs: 0) }
            return report
        case .report(let state):
            guard let results = state.results else {
                let message = "The page failed: \(state.error ?? "no report")"
                report.results = cases.map { Self.failed($0.id, message, durationMs: 0) }
                return report
            }
            if let startedAt = state.startedAt { report.startedAt = startedAt }
            report.results.append(contentsOf: results)
            sharedState = state
        }

        for entry in sharedState.fresh {
            let started = clock.now
            let page = await runPage(
                query: "\(baseQuery)&case=\(Self.percentEncoded(entry.id))",
                attach: entry.attach, attachDelayMs: entry.attachDelayMs,
                // The case's own timeout, plus time to report. The load has its own bound.
                deadlineMs: entry.timeoutMs + 5000,
                attachDeadlineMs: entry.timeoutMs)
            switch page {
            case .failed(let message):
                report.results.append(Self.failed(entry.id, message, durationMs: Self.milliseconds(clock.now - started)))
            case .report(let state):
                // A fresh page runs one case: exactly one result, for it.
                switch state.results {
                case let results? where results.count == 1 && results[0].id == entry.id:
                    report.results.append(results[0])
                case let results?:
                    let ids = results.map(\.id).joined(separator: ", ")
                    report.results.append(Self.failed(entry.id, "The page reported [\(ids)] instead of one result for \(entry.id)", durationMs: 0))
                case nil:
                    report.results.append(Self.failed(entry.id, "The page failed: \(state.error ?? "no result")", durationMs: 0))
                }
            }
        }
        return report
    }

    // MARK: - One page

    /// Loads the runner page once, in a new web view with a new bridge,
    /// with the native side attached as `attach` says.
    ///
    /// Each page gets its own `Bridge`: a bridge can be attached only once,
    /// and the native handshake state lasts for the page (spec §13.4).
    ///
    /// The page has ``loadTimeoutMs`` to load. `deadlineMs` and
    /// `attachDeadlineMs` count from when it has loaded, so that a slow load
    /// never uses up a case's own time (conformance/README.md, "Page load").
    func runPage(query: String, attach: String, attachDelayMs: Int, deadlineMs: Int, attachDeadlineMs: Int) async -> PageOutcome {
        let loadDeadline = clock.now.advanced(by: .milliseconds(Self.loadTimeoutMs))

        let bridge = Bridge()
        do {
            try ConformanceNative.register(on: bridge, allowedOrigin: Self.origin)
        } catch {
            return .failed("The native test API could not be registered: \(error)")
        }
        let page = makePage(bridge: bridge, attachBeforeLoad: attach == "beforeLoad")
        defer { page.close() }

        guard let url = URL(string: "\(Self.origin)/index.html\(query)") else {
            return .failed("Not a valid runner URL: \(query)")
        }
        page.webView.load(URLRequest(url: url))
        if let failure = await page.waitForLoad(until: loadDeadline) {
            return .failed(page.navigationFailure == nil && !page.contentProcessTerminated
                ? "The runner page did not load within \(Self.loadTimeoutMs) ms" : failure)
        }
        let loaded = clock.now
        let deadline = loaded.advanced(by: .milliseconds(deadlineMs))
        let attachDeadline = loaded.advanced(by: .milliseconds(attachDeadlineMs))

        if attach == "afterLoad" {
            try? await Task.sleep(for: .milliseconds(attachDelayMs))
            // Attach with ready held back: the channel appears, and the
            // adapter injects the shim again (conformance/README.md, "Late
            // attachment").
            page.attach(sendsReady: false)
            while true {
                do {
                    if let state = try await readState(page.webView, until: attachDeadline), state.transport == "found" { break }
                } catch let error as MalformedState {
                    return .failed(error.message)
                } catch {
                    // The page may not be ready for scripts yet: poll again.
                }
                guard clock.now < attachDeadline else {
                    return .failed("The case transport never found the platform transport")
                }
                try? await Task.sleep(for: Self.pollInterval)
            }
            bridge.sendReady()
        }

        var lastError: (any Error)?
        while true {
            if let failure = page.navigationFailure {
                return .failed("The runner page did not load: \(failure)")
            }
            do {
                if let state = try await readState(page.webView, until: deadline), state.done {
                    return .report(state)
                }
            } catch let error as MalformedState {
                return .failed(error.message)
            } catch {
                lastError = error
            }
            guard clock.now < deadline else {
                let detail = lastError.map { " (last script error: \($0))" } ?? ""
                return .failed("The page did not report within \(deadlineMs) ms\(detail)")
            }
            try? await Task.sleep(for: Self.pollInterval)
        }
    }

    // MARK: - Loading with retries

    /// A page could not be loaded, even in new web views.
    ///
    /// It is a `LocalizedError`, so that XCTest prints the description
    /// (one line per attempt) instead of `PageLoadFailed error 1.`
    struct PageLoadFailed: LocalizedError, CustomStringConvertible {
        var description: String
        var errorDescription: String? { description }
    }

    /// How long one web view may take to load a page in ``loadRetrying(path:)``
    /// before it is replaced by a new one.
    nonisolated static let loadAttemptLimit: Duration = .seconds(30)

    /// How long ``loadRetrying(path:)`` may take in all, across web views.
    nonisolated static let loadRetryLimit: Duration = .seconds(120)

    /// Loads `path` with the harness's own shim and the bridge detached, as
    /// for an `afterLoad` case, and returns the loaded page.
    ///
    /// On a CI iOS simulator, the first web view of a test process waits for
    /// WebKit's processes to launch, which has taken over 20 s, and its web
    /// content process has been seen to become unresponsive and never finish
    /// the load, while later web views in the same process load normally. So
    /// a web view that has not loaded the page after ``loadAttemptLimit``, or
    /// whose web content process terminated, is closed and the page is
    /// loaded in a new one, within ``loadRetryLimit`` in all. A navigation
    /// failure is not retried: it is not a slow launch.
    ///
    /// Every attempt after the first gets its own non-persistent website
    /// data store (`isolated`), so that WebKit starts a new web content
    /// process for it. With the default store, a CI run whose retries all
    /// failed logged only the first, stalled web content process (#242).
    /// The error lists every attempt.
    func loadRetrying(path: String) async throws -> Page {
        let deadline = clock.now.advanced(by: Self.loadRetryLimit)
        var attempts: [String] = []
        while true {
            let started = clock.now
            let page = makePage(bridge: Bridge(), attachBeforeLoad: false, isolated: !attempts.isEmpty)
            page.webView.load(URLRequest(url: URL(string: "\(Self.origin)\(path)")!))
            let attemptDeadline = min(started.advanced(by: Self.loadAttemptLimit), deadline)
            guard let failure = await page.waitForLoad(until: attemptDeadline) else {
                return page
            }
            attempts.append("attempt \(attempts.count + 1): \(page.loadState(since: started)): \(failure)")
            page.close()
            guard page.navigationFailure == nil, clock.now < deadline else {
                throw PageLoadFailed(description: "\(path) did not load: " + attempts.joined(separator: "; "))
            }
        }
    }

    private static var isWarm = false

    /// Loads a blank page once per test process, with the retries of
    /// ``loadRetrying(path:)``, so that WebKit's processes have started
    /// before a test loads its first page.
    ///
    /// The first web view of a process is the one that has been seen to
    /// stall on a CI iOS simulator, and the test that happens to run first
    /// should not pay for it. This runs before a harness starts loading any
    /// page, so it does not change the page-load contract
    /// (conformance/README.md, "Page load").
    static func warmUp() async throws {
        guard !isWarm else { return }
        let harness = ConformanceHarness(extraPages: ["/warm-up.html": "<!doctype html><title>warm-up</title>"])
        let page = try await harness.loadRetrying(path: "/warm-up.html")
        page.close()
        isWarm = true
    }

    /// A web view whose configuration serves the runner files. With
    /// `attachBeforeLoad`, the bridge is attached to the configuration;
    /// otherwise the page gets the adapter's own shim as a document-start
    /// script that the harness adds itself, and the bridge stays detached
    /// until ``Page/attach(sendsReady:)``. With `isolated`, the web view gets
    /// a new non-persistent website data store, which WebKit never shares a
    /// web content process with another store's pages.
    func makePage(bridge: Bridge, attachBeforeLoad: Bool, isolated: Bool = false) -> Page {
        let configuration = WKWebViewConfiguration()
        if isolated {
            configuration.websiteDataStore = .nonPersistent()
        }
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: Self.scheme)
        if attachBeforeLoad {
            bridge.attach(to: configuration)
        } else {
            configuration.userContentController.addUserScript(WKUserScript(
                source: Shim.source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: configuration)
        return Page(webView: webView, bridge: bridge, isAttached: attachBeforeLoad)
    }

    /// One loaded page: its web view, its bridge, and its navigation state.
    @MainActor
    final class Page: NSObject, WKNavigationDelegate {
        let webView: WKWebView
        let bridge: Bridge
        private(set) var isAttached: Bool
        private(set) var isLoaded = false
        private(set) var navigationFailure: (any Error)?
        /// Whether the page's web content process terminated. WebKit reports
        /// no navigation failure for it, so without this a load would only
        /// time out.
        private(set) var contentProcessTerminated = false
        private let clock = ContinuousClock()
        #if os(iOS)
        /// The window that shows the web view on iOS.
        ///
        /// A web view in no window is a hidden page (`visibilityState` is
        /// `hidden`), and WebKit may suspend its web content process. On a
        /// loaded CI iOS simulator, that suspended the runner page for
        /// minutes and made cases miss their timeouts. In a shown window, the
        /// page is visible and keeps running. xctest has no `UIApplication`,
        /// but a window still gets a foreground screen-based scene.
        private let window: UIWindow
        #endif

        init(webView: WKWebView, bridge: Bridge, isAttached: Bool) {
            self.webView = webView
            self.bridge = bridge
            self.isAttached = isAttached
            #if os(iOS)
            window = UIWindow(frame: webView.frame)
            #endif
            super.init()
            // The web view holds its delegate weakly; the harness keeps the
            // page alive for as long as it uses the web view.
            webView.navigationDelegate = self
            #if os(iOS)
            window.addSubview(webView)
            window.isHidden = false
            #endif
        }

        /// Attaches the bridge to the loaded page. With `sendsReady` false,
        /// ready is held back until `bridge.sendReady()`.
        func attach(sendsReady: Bool) {
            bridge.attach(to: webView, sendsReady: sendsReady)
            isAttached = true
        }

        /// Waits until the page has loaded; returns why it did not, if it
        /// did not by `deadline` or its web content process terminated.
        ///
        /// Termination is checked before the load: WebKit can report
        /// `didFinish` and then the termination during one polling sleep,
        /// and a page whose process is gone is not a loaded page.
        func waitForLoad(until deadline: ContinuousClock.Instant) async -> String? {
            while true {
                if contentProcessTerminated {
                    return "The runner page did not load: its web content process terminated"
                }
                if isLoaded {
                    return nil
                }
                if let navigationFailure {
                    return "The runner page did not load: \(navigationFailure)"
                }
                guard clock.now < deadline else {
                    return "The runner page did not load in time"
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        /// What the web view showed of a load that started at `started`,
        /// for the error of a page that did not load.
        func loadState(since started: ContinuousClock.Instant) -> String {
            let waited = String(format: "%.1f", Double(ConformanceHarness.milliseconds(clock.now - started)) / 1000)
            let progress = String(format: "%.2f", webView.estimatedProgress)
            return "waited \(waited) s, isLoading \(webView.isLoading), estimatedProgress \(progress), "
                + "content process terminated \(contentProcessTerminated)"
        }

        func close() {
            if isAttached { bridge.detach() }
            webView.stopLoading()
            webView.navigationDelegate = nil
            #if os(iOS)
            webView.removeFromSuperview()
            window.isHidden = true
            #endif
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoaded = true
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            navigationFailure = error
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            navigationFailure = error
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            contentProcessTerminated = true
        }
    }

    // MARK: - Reading the page

    /// Reads `globalThis.__slimbridgeConformance`, or `nil` while the page
    /// has not set it. Each result keeps its JSON text as the page wrote
    /// it, so the report has every member of it unchanged.
    private static let readStateSource = """
        const s = globalThis.__slimbridgeConformance;
        if (!s) return null;
        if (!s.done) return JSON.stringify({ done: false, transport: s.transport });
        const r = s.report;
        return JSON.stringify({
          done: true,
          transport: s.transport,
          error: s.error === undefined ? null : String(s.error),
          startedAt: r ? r.startedAt : null,
          results: r ? r.results.map((x) => ({
            id: x.id,
            status: x.status,
            message: x.failure ? String(x.failure.message) : null,
            step: x.failure ? String(x.failure.step) : null,
            text: JSON.stringify(x),
          })) : null,
          fresh: (s.fresh || []).map((e) => {
            const native = (e.setup && e.setup.native) || {};
            return {
              id: e.id,
              attach: native.attach || 'beforeLoad',
              attachDelayMs: native.attachDelayMs || 0,
              timeoutMs: e.timeoutMs,
            };
          }),
        });
        """

    /// A page state the harness cannot read. The page reports it once, so
    /// the harness fails the page rather than drop the entries it cannot
    /// read, which would let cases go missing from the report.
    struct MalformedState: Error {
        var message: String
    }

    func readState(_ webView: WKWebView, until deadline: ContinuousClock.Instant) async throws -> PageState? {
        guard let text = try await Self.evaluate(Self.readStateSource, in: webView, until: deadline) else { return nil }
        return try Self.parseState(text)
    }

    /// Parses the text that `readStateSource` returns.
    nonisolated static func parseState(_ text: String) throws -> PageState {
        let parsed: JSONValue
        do {
            parsed = try JSONParser.parse(text)
        } catch {
            throw MalformedState(message: "The page state is not JSON: \(error)")
        }
        guard case .object(let state) = parsed else {
            throw MalformedState(message: "The page state is not an object")
        }
        var results: [CaseResult]?
        if let values = state["results"]?.arrayValue {
            results = try values.enumerated().map { index, value in
                guard let id = value["id"]?.stringValue, let status = value["status"]?.stringValue,
                      let text = value["text"]?.stringValue else {
                    throw MalformedState(message: "Result \(index) of the page has no id, status, or text")
                }
                return CaseResult(
                    id: id, status: status,
                    failureMessage: value["message"]?.stringValue,
                    failureStep: value["step"]?.stringValue,
                    text: text)
            }
        }
        let fresh: [FreshEntry] = try (state["fresh"]?.arrayValue ?? []).enumerated().map { index, value in
            guard let id = value["id"]?.stringValue else {
                throw MalformedState(message: "Fresh entry \(index) of the page has no id")
            }
            return FreshEntry(
                id: id,
                attach: value["attach"]?.stringValue ?? "beforeLoad",
                attachDelayMs: value["attachDelayMs"]?.intValue ?? 0,
                timeoutMs: value["timeoutMs"]?.intValue ?? defaultCaseTimeoutMs)
        }
        return PageState(
            done: state["done"] == .bool(true),
            transport: state["transport"]?.stringValue,
            startedAt: state["startedAt"]?.stringValue,
            results: results,
            fresh: fresh,
            error: state["error"]?.stringValue)
    }

    /// Runs `body` as an async function in the page world and returns its
    /// result, which must be a string or `null`.
    ///
    /// Throws ``EvaluationTimedOut`` when the page has not answered by
    /// `deadline`. A stalled WebContent process never calls the completion
    /// handler, so without the bound a caller could neither enforce its
    /// deadlines nor report a failure. The deadline is required, so that no
    /// caller can leave an evaluation unbounded.
    static func evaluate(
        _ body: String, in webView: WKWebView, until deadline: ContinuousClock.Instant
    ) async throws -> String? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String?, any Error>) in
            let once = ResumeOnce(continuation)
            webView.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { result in
                switch result {
                case .success(let value): once.resume(with: .success(value as? String))
                case .failure(let error): once.resume(with: .failure(error))
                }
            }
            Task { @MainActor in
                try? await Task.sleep(until: deadline, clock: .continuous)
                once.resume(with: .failure(EvaluationTimedOut()))
            }
        }
    }

    /// The page did not answer an evaluation by its deadline.
    struct EvaluationTimedOut: Error, CustomStringConvertible {
        var description: String { "The page did not answer a script evaluation in time" }
    }

    /// Resumes a continuation once: the first of the completion handler and
    /// the deadline wins, and the other is ignored.
    @MainActor
    final class ResumeOnce {
        private var continuation: CheckedContinuation<String?, any Error>?

        init(_ continuation: CheckedContinuation<String?, any Error>) {
            self.continuation = continuation
        }

        func resume(with result: Result<String?, any Error>) {
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    // MARK: - Cases and results

    /// Every case's id and effective timeout, read from conformance/cases/.
    /// These are the ids the report must have, one result each.
    /// A case file that cannot be read keeps the default timeout: the
    /// timeouts only bound how long the shared page may take.
    nonisolated static func cases() -> [(id: String, timeoutMs: Int)] {
        guard let enumerator = FileManager.default.enumerator(at: casesDirectory, includingPropertiesForKeys: nil) else { return [] }
        var cases: [(id: String, timeoutMs: Int)] = []
        for case let url as URL in enumerator where url.pathExtension == "json" {
            // Cases live at cases/{area}/{name}.json, and the id is
            // `{area}/{name}` (conformance/tools/validate_cases.py checks it).
            var id = url.deletingLastPathComponent().lastPathComponent + "/" + url.deletingPathExtension().lastPathComponent
            var timeoutMs = defaultCaseTimeoutMs
            if let data = try? Data(contentsOf: url),
               let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                if let value = object["id"] as? String { id = value }
                if let value = object["timeoutMs"] as? Int { timeoutMs = value }
            }
            cases.append((id, timeoutMs))
        }
        return cases.sorted { $0.id < $1.id }
    }

    /// What is wrong with the result ids of a report, compared with the
    /// ids of the cases: every case must have exactly one result, and every
    /// result must belong to a case. Empty when the ids match.
    nonisolated static func idProblems(in ids: [String], expected: [String]) -> [String] {
        var counts: [String: Int] = [:]
        for id in ids { counts[id, default: 0] += 1 }
        let expectedSet = Set(expected)
        var problems: [String] = []
        for id in expected.sorted() where counts[id] == nil {
            problems.append("\(id): the report has no result for this case")
        }
        for (id, count) in counts.sorted(by: { $0.key < $1.key }) {
            if !expectedSet.contains(id) {
                problems.append("\(id): the report has a result for no known case")
            } else if count > 1 {
                problems.append("\(id): the report has \(count) results for this case")
            }
        }
        return problems
    }

    nonisolated static func failed(_ id: String, _ message: String, durationMs: Int) -> CaseResult {
        let value: JSONValue = [
            "id": .string(id),
            "status": "fail",
            "durationMs": .number(String(durationMs)),
            "failure": ["step": .null, "message": .string(message)],
        ]
        return CaseResult(id: id, status: "fail", failureMessage: message, failureStep: "null", text: value.jsonText)
    }

    nonisolated static func milliseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return Int(seconds) * 1000 + Int(attoseconds / 1_000_000_000_000_000)
    }

    nonisolated static func percentEncoded(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? text
    }

    /// The current time in UTC, as RFC 3339 without fractional seconds.
    nonisolated static func utcNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }
}

/// Serves the runner files (`index.html`, `cases.js`, `runner.js`) from
/// conformance/runner/ for `slimbridge-test://conformance/`, and any extra
/// pages a test adds.
@MainActor
final class RunnerSchemeHandler: NSObject, WKURLSchemeHandler {
    private static let files: [String: (name: String, mimeType: String)] = [
        "/index.html": ("index.html", "text/html"),
        "/cases.js": ("cases.js", "text/javascript"),
        "/runner.js": ("runner.js", "text/javascript"),
    ]

    /// Extra pages by path (such as `/ready-hold.html`), as HTML text.
    let extraPages: [String: String]

    init(extraPages: [String: String]) {
        self.extraPages = extraPages
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url, url.host == ConformanceHarness.host else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let data: Data
        let mimeType: String
        if let html = extraPages[url.path] {
            data = Data(html.utf8)
            mimeType = "text/html"
        } else if let file = Self.files[url.path],
                  let contents = try? Data(contentsOf: ConformanceHarness.runnerDirectory.appendingPathComponent(file.name)) {
            data = contents
            mimeType = file.mimeType
        } else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        urlSchemeTask.didReceive(URLResponse(url: url, mimeType: mimeType, expectedContentLength: data.count, textEncodingName: "utf-8"))
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
}

extension JSONValue {
    subscript(member: String) -> JSONValue? {
        guard case .object(let members) = self else { return nil }
        return members[Key(member)]
    }

    var stringValue: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    var arrayValue: [JSONValue]? {
        guard case .array(let value) = self else { return nil }
        return value
    }

    var intValue: Int? {
        guard case .number(let text) = self else { return nil }
        return Int(text) ?? Double(text).flatMap { Int(exactly: $0) }
    }
}
