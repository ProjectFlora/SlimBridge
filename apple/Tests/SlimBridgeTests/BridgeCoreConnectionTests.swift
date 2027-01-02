import Foundation
import XCTest
@testable import SlimBridge

/// The connection check (spec §13.4, #347): the app's calls and events go out
/// only to a page that showed it is connected.
final class BridgeCoreConnectionTests: XCTestCase {
    // MARK: - Helpers

    private static let origin = WebOrigin(parsing: "https://app.example")
    private static let ready = #"{"event":"slimbridge.ready"}"#

    private static func hello(_ id: String) -> String {
        #"{"id":"\#(id)","method":"slimbridge.hello","params":{"versions":[1]}}"#
    }

    private static func helloResult(_ id: String) -> String { #"{"id":"\#(id)","result":{"version":1}}"# }

    private static func ping(_ number: Int) -> String { #"{"id":"native-ping-\#(number)","method":"slimbridge.ping"}"# }

    private static func answer(_ number: Int, _ code: Int) -> String {
        #"{"id":"native-ping-\#(number)","error":{"code":\#(code),"message":"m"}}"#
    }

    private static func event(_ name: String) -> String { #"{"event":"\#(name)"}"# }

    /// Jobs that run only when the test says so.
    private final class JobQueue: @unchecked Sendable {
        private let lock = NSLock()
        private var jobs: [@Sendable () -> Void] = []

        func add(_ job: @escaping @Sendable () -> Void) { lock.withLock { jobs.append(job) } }

        func runAll() {
            while let job = lock.withLock({ jobs.isEmpty ? nil : jobs.removeFirst() }) { job() }
        }
    }

    private struct DeliveryFailure: Error {}

    @MainActor
    private final class Log {
        /// Everything that was handed to the transport, in order.
        var wire: [String] = []
        var kinds: [Diagnostic.Kind] = []
        /// The texts whose delivery fails: those that contain it.
        var fails: String?
        var onDiagnostic: (@MainActor () -> Void)?
    }

    @MainActor
    private final class Harness {
        let core: BridgeCore
        let worker: JobQueue
        let main: JobQueue
        let log: Log

        /// With `onWorker`, messages wait until `run()`. Without it they are
        /// handled at once.
        init(onWorker: Bool = false, delivery: AllowedOrigins? = .origins(["https://app.example"])) throws {
            let log = Log()
            let worker = JobQueue()
            let main = JobQueue()
            self.log = log
            self.worker = worker
            self.main = main
            let scheduler = onWorker
                ? MessageScheduler(
                    parse: { worker.add($0) },
                    post: { action in main.add { MainActor.assumeIsolated { action() } } })
                : MessageScheduler.inPlace
            core = BridgeCore(
                maxMessageSize: 1_048_576,
                onDiagnostic: {
                    log.kinds.append($0.kind)
                    log.onDiagnostic?()
                },
                scheduler: scheduler)
            core.deliver = { text, _, _, completion in
                log.wire.append(text)
                if let fails = log.fails, text.contains(fails) {
                    completion(false, DeliveryFailure())
                } else {
                    completion(true, nil)
                }
            }
            if let delivery { try core.setDeliveryAllowedOrigins(delivery) }
            core.startPage(token: "page-1", origin: BridgeCoreConnectionTests.origin)
        }

        /// What was sent since the last call.
        func takeWire() -> [String] {
            defer { log.wire.removeAll() }
            return log.wire
        }

        /// Receives `text`, and returns once the core has queued, handled, or
        /// dropped it.
        func receive(_ text: String, isMainFrame: Bool = true) async {
            let started = SettledFlag()
            _ = Task { @MainActor in
                // `receive` does not suspend before the message is queued, so
                // the flag is seen only after that.
                started.markSettled()
                _ = await core.receive(text, isMainFrame: isMainFrame, origin: BridgeCoreConnectionTests.origin)
            }
            while !started.isSettled { await Task.yield() }
        }

        func run() {
            // A retry step adds a job of its own.
            for _ in 0..<3 {
                worker.runAll()
                main.runAll()
            }
        }

        /// Starts a call, and returns once it is queued or outstanding.
        func call(timeout: Duration = .zero) async -> Task<JSONValue, any Error> {
            let before = core.queuedMessageCount + core.outstandingCallCount
            let call = Task { @MainActor in try await core.call("page.read", params: nil, timeout: timeout) }
            let limit = ContinuousClock.now.advanced(by: .seconds(5))
            while core.queuedMessageCount + core.outstandingCallCount == before {
                guard ContinuousClock.now < limit else {
                    XCTFail("The call was not registered")
                    break
                }
                await Task.yield()
            }
            return call
        }
    }

    @MainActor
    private func assertNotConnected(
        _ call: Task<JSONValue, any Error>, _ what: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        do {
            let result = try await awaitSettled(call, what)
            XCTFail("\(what) settled with \(result)", file: file, line: line)
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.notConnected, what, file: file, line: line)
        }
    }

    // MARK: - Holding and releasing the queue

    @MainActor
    func testHoldsMessagesUntilThePageAnswersThePing() async throws {
        let harness = try Harness()
        try harness.core.emit("page.first", data: nil)
        await harness.receive(Self.hello("js-1"))
        try harness.core.emit("page.second", data: nil)
        let call = await harness.call()
        XCTAssertEqual(harness.takeWire(), [Self.helloResult("js-1"), Self.ping(1)])
        XCTAssertTrue(harness.core.isHandshakeComplete)
        XCTAssertFalse(harness.core.isPageConfirmed)
        await harness.receive(Self.answer(1, -32601))
        XCTAssertEqual(harness.takeWire(), [
            Self.event("page.first"), Self.event("page.second"), #"{"id":"native-1","method":"page.read"}"#,
        ])
        XCTAssertEqual(harness.core.queuedByteCount, 0)
        await harness.receive(#"{"id":"native-1","result":7}"#)
        let result = try await awaitSettled(call, "the call")
        XCTAssertEqual(result, 7)
        // From now on, messages go out at once.
        try harness.core.emit("page.third", data: nil)
        XCTAssertEqual(harness.takeWire(), [Self.event("page.third")])
        XCTAssertEqual(harness.log.kinds, [])
    }

    @MainActor
    func testWhatConfirmsThePage() async throws {
        let confirming = [
            Self.answer(1, -32601),
            Self.answer(1, -32603),
            #"{"id":"native-ping-1","result":null}"#,
            // No allowlist: this request is refused with -32000.
            #"{"id":"js-2","method":"device.read"}"#,
            Self.event("page.opened"),
        ]
        for text in confirming {
            let harness = try Harness()
            try harness.core.emit("page.changed", data: nil)
            await harness.receive(Self.hello("js-1"))
            _ = harness.takeWire()
            await harness.receive(text)
            XCTAssertEqual(harness.takeWire(), [Self.event("page.changed")], text)
            XCTAssertTrue(harness.core.isPageConfirmed, text)
        }
        let others = [
            #"{"id":"js-2","method":"slimbridge.other"}"#,
            Self.event("slimbridge.other"),
            Self.answer(2, -32601),
            #"{"id":"native-ping-1"}"#,
        ]
        for text in others {
            let harness = try Harness()
            await harness.receive(Self.hello("js-1"))
            await harness.receive(text)
            XCTAssertFalse(harness.core.isPageConfirmed, text)
        }
        // A subframe proves nothing about the page.
        let harness = try Harness()
        await harness.receive(Self.hello("js-1"))
        await harness.receive(#"{"id":"js-2","method":"device.read"}"#, isMainFrame: false)
        XCTAssertFalse(harness.core.isPageConfirmed)
    }

    @MainActor
    func testALaterHelloHoldsMessagesAgain() async throws {
        let harness = try Harness()
        await harness.receive(Self.hello("js-1"))
        await harness.receive(Self.answer(1, -32601))
        let call = await harness.call()
        _ = harness.takeWire()
        // The page has a new copy of the JS side.
        await harness.receive(Self.hello("b-1"))
        try harness.core.emit("page.changed", data: nil)
        XCTAssertEqual(harness.takeWire(), [Self.helloResult("b-1"), Self.ping(2)])
        // A call that was sent before still settles.
        await harness.receive(#"{"id":"native-1","result":7}"#)
        let result = try await awaitSettled(call, "the earlier call")
        XCTAssertEqual(result, 7)
        await harness.receive(Self.answer(2, -32601))
        XCTAssertEqual(harness.takeWire(), [Self.event("page.changed")])
        // A version mismatch changes nothing.
        await harness.receive(#"{"id":"c-1","method":"slimbridge.hello","params":{"versions":[2]}}"#)
        XCTAssertTrue(harness.core.isPageConfirmed)
    }

    @MainActor
    func testWithoutAnAnswerCallsTimeOutAndTheRestSettlesWithThePage() async throws {
        let harness = try Harness()
        await harness.receive(Self.hello("js-1"))
        try harness.core.emit("page.changed", data: nil)
        let untimed = await harness.call()
        let timed = await harness.call(timeout: .milliseconds(50))
        do {
            _ = try await awaitSettled(timed, "the call with a timeout")
            XCTFail("The call should have timed out")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.timeout)
        }
        XCTAssertEqual(harness.log.kinds, [])
        harness.core.startPage(token: "page-2", origin: Self.origin)
        try await assertNotConnected(untimed, "the call without a timeout")
        XCTAssertEqual(harness.log.kinds, [.eventDropped])
    }

    @MainActor
    func testTheQueueBoundAppliesDuringTheCheck() async throws {
        let harness = try Harness()
        await harness.receive(Self.hello("js-1"))
        harness.core.queueSizeLimit = Self.event("page.changed").utf8.count
        try harness.core.emit("page.changed", data: nil)
        XCTAssertEqual(harness.log.kinds, [])
        try harness.core.emit("page.changed", data: nil)
        XCTAssertEqual(harness.log.kinds, [.eventDropped])
    }

    @MainActor
    func testThePingIsNotSubjectToTheDeliveryAllowlist() async throws {
        let harness = try Harness(delivery: nil)
        try harness.core.emit("page.changed", data: nil)
        await harness.receive(Self.hello("js-1"))
        XCTAssertEqual(harness.takeWire(), [Self.helloResult("js-1"), Self.ping(1)])
        await harness.receive(Self.answer(1, -32601))
        XCTAssertEqual(harness.takeWire(), [])
        XCTAssertEqual(harness.log.kinds, [.deliveryOriginNotAllowed])
    }

    // MARK: - Retries

    @MainActor
    func testALostHelloResultIsRecovered() async throws {
        let harness = try Harness()
        try harness.core.emit("page.changed", data: nil)
        await harness.receive(Self.hello("js-1"))
        _ = harness.takeWire()
        await harness.receive(Self.answer(1, -32004))
        XCTAssertEqual(harness.takeWire(), [Self.ready, Self.ping(2)])
        // The page sends a new hello, and then answers the second ping.
        await harness.receive(Self.hello("js-2"))
        XCTAssertEqual(harness.takeWire(), [Self.helloResult("js-2"), Self.ping(3)])
        await harness.receive(Self.answer(2, -32004))
        XCTAssertEqual(harness.takeWire(), [])
        await harness.receive(Self.answer(3, -32601))
        XCTAssertEqual(harness.takeWire(), [Self.event("page.changed")])
        XCTAssertEqual(harness.log.kinds, [])
    }

    @MainActor
    func testTheRetryWaitsForTheMessagesReceivedBeforeIt() async throws {
        let harness = try Harness(onWorker: true)
        await harness.receive(Self.hello("js-1"))
        harness.run()
        _ = harness.takeWire()
        await harness.receive(Self.answer(1, -32004))
        await harness.receive(#"{"event":"bad"}"#)
        // A ready signal that already waits is not sent twice.
        harness.core.sendReady()
        harness.worker.runAll()
        XCTAssertEqual(harness.takeWire(), [])
        harness.run()
        XCTAssertEqual(harness.log.kinds, [.invalidMessage])
        XCTAssertEqual(harness.takeWire(), [Self.ready, Self.ping(2)])
    }

    @MainActor
    func testAHelloThatWaitsCancelsTheRetry() async throws {
        let harness = try Harness(onWorker: true)
        await harness.receive(Self.hello("js-1"))
        harness.run()
        _ = harness.takeWire()
        await harness.receive(Self.answer(1, -32004))
        await harness.receive(Self.hello("js-2"))
        harness.run()
        XCTAssertEqual(harness.takeWire(), [Self.helloResult("js-2"), Self.ping(2)])
        // The retry that was off does not count: the new check has all three.
        for number in 2...4 {
            await harness.receive(Self.answer(number, -32004))
            harness.run()
            XCTAssertEqual(harness.takeWire(), [Self.ready, Self.ping(number + 1)])
        }
        await harness.receive(Self.answer(5, -32004))
        harness.run()
        XCTAssertEqual(harness.takeWire(), [])
        XCTAssertTrue(harness.core.hasCheckFailed)
    }

    @MainActor
    func testThePageFailsAfterThreeRetries() async throws {
        let harness = try Harness()
        try harness.core.emit("page.changed", data: nil)
        let queued = await harness.call()
        await harness.receive(Self.hello("js-1"))
        for number in 1...3 {
            await harness.receive(Self.answer(number, -32004))
            XCTAssertFalse(harness.core.hasCheckFailed)
        }
        _ = harness.takeWire()
        await harness.receive(Self.answer(4, -32004))
        XCTAssertTrue(harness.core.hasCheckFailed)
        XCTAssertEqual(harness.takeWire(), [])
        XCTAssertEqual(harness.log.kinds, [.eventDropped])
        XCTAssertEqual(harness.core.queuedByteCount, 0)
        try await assertNotConnected(queued, "the queued call")
        // Nothing waits for this page any more.
        try harness.core.emit("page.changed", data: nil)
        XCTAssertEqual(harness.log.kinds, [.eventDropped, .eventDropped])
        let core = harness.core
        try await assertNotConnected(
            Task { @MainActor in try await core.call("page.read", params: nil, timeout: .zero) }, "a new call")
        // A hello starts a new check, but does not give the retries back.
        await harness.receive(Self.hello("js-2"))
        XCTAssertEqual(harness.takeWire(), [Self.helloResult("js-2"), Self.ping(5)])
        await harness.receive(Self.answer(5, -32004))
        XCTAssertTrue(harness.core.hasCheckFailed)
        // A request from the page shows that it is connected after all.
        await harness.receive(#"{"id":"js-3","method":"device.read"}"#)
        XCTAssertTrue(harness.core.isPageConfirmed)
    }

    @MainActor
    func testAPingThatIsNotDeliveredFailsThePage() async throws {
        let harness = try Harness()
        harness.log.fails = "slimbridge.ping"
        try harness.core.emit("page.changed", data: nil)
        await harness.receive(Self.hello("js-1"))
        XCTAssertTrue(harness.core.hasCheckFailed)
        XCTAssertEqual(harness.log.kinds, [.deliveryError, .eventDropped])
        _ = harness.takeWire()
        await harness.receive(Self.event("page.opened"))
        try harness.core.emit("page.changed", data: nil)
        XCTAssertEqual(harness.takeWire(), [Self.event("page.changed")])
    }

    @MainActor
    func testACallCancelledBeforeTheCheckFailsEndsWithCancelled() async throws {
        let harness = try Harness()
        await harness.receive(Self.hello("js-1"))
        let call = await harness.call()
        harness.log.fails = "slimbridge.ping"
        // The cancellation schedules a settlement that can only run after this
        // turn. The check fails in the same turn, while the call is queued.
        call.cancel()
        _ = await harness.core.receive(Self.hello("js-2"), isMainFrame: true, origin: Self.origin)
        do {
            let result = try await awaitSettled(call, "the cancelled call")
            XCTFail("The call settled with \(result)")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.cancelled)
        }
    }

    @MainActor
    func testADiagnosticsHookThatEmitsDoesNotRecurseOnAFailedPage() async throws {
        let harness = try Harness()
        harness.log.fails = "slimbridge.ping"
        await harness.receive(Self.hello("js-1"))
        XCTAssertEqual(harness.log.kinds, [.deliveryError])
        let core = harness.core
        harness.log.onDiagnostic = { try? core.emit("diagnostics.reported", data: nil) }
        try core.emit("page.changed", data: nil)
        XCTAssertEqual(harness.log.kinds, [.deliveryError, .eventDropped])
    }

    @MainActor
    func testACallCancelledDuringAnInterruptedFlushDoesNotGoBackToTheQueue() async throws {
        let harness = try Harness(onWorker: true)
        let core = harness.core
        let log = harness.log
        let main = harness.main
        try core.emit("page.first", data: nil)
        await harness.receive(Self.hello("js-1"))
        harness.run()
        let call = await harness.call()
        try core.emit("page.second", data: nil)
        // The report of the failed event cancels the call and lets a hello in,
        // as a nested loop can, while the queue is sent.
        log.fails = "page.first"
        log.onDiagnostic = {
            log.onDiagnostic = nil
            call.cancel()
            main.runAll()
        }
        await harness.receive(Self.answer(1, -32601))
        await harness.receive(Self.hello("js-2"))
        harness.run()
        // Checked in the same turn: the settlement that the cancellation
        // schedules has not run yet, and only the event is left.
        XCTAssertFalse(core.isPageConfirmed)
        XCTAssertEqual(core.queuedMessageCount, 1)
        XCTAssertEqual(core.queuedByteCount, Self.event("page.second").utf8.count)
        do {
            let result = try await awaitSettled(call, "the cancelled call")
            XCTFail("The call settled with \(result)")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.cancelled)
        }
    }

    @MainActor
    func testARequestOfAPageThatGoesAwayDuringTheFlushIsNotHandled() async throws {
        let harness = try Harness()
        try harness.core.emit("page.first", data: nil)
        await harness.receive(Self.hello("js-1"))
        harness.log.fails = "page.first"
        let core = harness.core
        let log = harness.log
        log.onDiagnostic = {
            log.onDiagnostic = nil
            core.startPage(token: "page-2", origin: BridgeCoreConnectionTests.origin)
        }
        await harness.receive(#"{"id":"js-2","method":"device.read"}"#)
        // Handled, the request would be refused and reported.
        XCTAssertEqual(harness.log.kinds, [.deliveryError])
        XCTAssertFalse(harness.core.isPageConfirmed)
    }

    // MARK: - Dropped messages

    @MainActor
    func testAMessageDroppedDuringTheCheckCausesOneNewPing() async throws {
        for isMainFrame in [true, false] {
            let harness = try Harness(onWorker: true)
            await harness.receive(Self.hello("js-1"))
            harness.run()
            _ = harness.takeWire()
            harness.core.backlogCountLimit = 1
            await harness.receive("{", isMainFrame: isMainFrame)
            await harness.receive(Self.answer(1, -32601), isMainFrame: isMainFrame)
            await harness.receive(Self.answer(1, -32601), isMainFrame: isMainFrame)
            XCTAssertEqual(harness.takeWire(), [])
            harness.run()
            XCTAssertEqual(harness.log.kinds, [.parseQueueFull, .parseQueueFull, .parseError])
            // A subframe never answers a ping.
            XCTAssertEqual(harness.takeWire(), isMainFrame ? [Self.ping(2)] : [])
            harness.run()
            XCTAssertEqual(harness.takeWire(), [])
        }
    }

    @MainActor
    func testADroppedMessageCausesNoPingWhenARetryWaits() async throws {
        let harness = try Harness(onWorker: true)
        await harness.receive(Self.hello("js-1"))
        harness.run()
        _ = harness.takeWire()
        harness.core.backlogCountLimit = 1
        await harness.receive(Self.answer(1, -32004))
        await harness.receive("{")
        harness.run()
        XCTAssertEqual(harness.takeWire(), [Self.ready, Self.ping(2)])
    }

    // MARK: - Restored pages

    @MainActor
    func testARestoredPageKeepsItsConfirmation() async throws {
        let harness = try Harness()
        await harness.receive(Self.hello("js-1"))
        await harness.receive(Self.answer(1, -32601))
        harness.core.startPage(token: "page-2", origin: Self.origin)
        _ = harness.takeWire()
        XCTAssertTrue(harness.core.restorePage(token: "page-1", origin: Self.origin))
        XCTAssertTrue(harness.core.isPageConfirmed)
        try harness.core.emit("page.changed", data: nil)
        XCTAssertEqual(harness.takeWire(), [Self.event("page.changed")])
    }

    @MainActor
    func testARestoredPageThatWasNotConfirmedIsCheckedAgain() async throws {
        let harness = try Harness(onWorker: true)
        await harness.receive(Self.hello("js-1"))
        harness.run()
        // The answer still waits when the page is left.
        await harness.receive(Self.answer(1, -32601))
        harness.core.startPage(token: "page-2", origin: Self.origin)
        harness.run()
        _ = harness.takeWire()
        XCTAssertTrue(harness.core.restorePage(token: "page-1", origin: Self.origin))
        try harness.core.emit("page.changed", data: nil)
        XCTAssertEqual(harness.takeWire(), [Self.ping(2)])
        // An answer to a ping from before the page was left counts no more.
        await harness.receive(Self.answer(1, -32601))
        harness.run()
        XCTAssertEqual(harness.takeWire(), [])
        await harness.receive(Self.answer(2, -32601))
        harness.run()
        XCTAssertEqual(harness.takeWire(), [Self.event("page.changed")])
    }
}
