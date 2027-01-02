import Foundation
import XCTest
@testable import SlimBridge

/// The messages that wait to be parsed and applied (spec §10.2, #330): their
/// bound, their order, and what happens to them when the page goes away.
final class BridgeCoreBacklogTests: XCTestCase {
    // MARK: - Helpers

    private static let origin = WebOrigin(parsing: "https://app.example")
    private static let hello = #"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#
    private static let helloResult = #"{"id":"js-0","result":{"version":1}}"#
    private static let ready = #"{"event":"slimbridge.ready"}"#

    private static func request(_ id: Int) -> String { #"{"id":"js-\#(id)","method":"device.none"}"# }

    private static func notFound(_ id: Int) -> String {
        #"{"id":"js-\#(id)","error":{"code":-32601,"message":"Method not found: device.none"}}"#
    }

    /// Jobs that run only when the test says so.
    private final class JobQueue: @unchecked Sendable {
        private let lock = NSLock()
        private var jobs: [@Sendable () -> Void] = []

        func add(_ job: @escaping @Sendable () -> Void) { lock.withLock { jobs.append(job) } }

        func runNext() -> Bool {
            guard let job = lock.withLock({ jobs.isEmpty ? nil : jobs.removeFirst() }) else { return false }
            job()
            return true
        }

        func runAll() { while runNext() {} }
    }

    @MainActor
    private final class Log {
        var sent: [String] = []
        /// The pings of the connection check, kept apart from `sent`.
        var pings: [String] = []
        var kinds: [Diagnostic.Kind] = []
    }

    /// A core whose parse worker and main queue run only when the test says so.
    @MainActor
    private final class Harness {
        let worker: JobQueue
        let main: JobQueue
        let core: BridgeCore
        private let log: Log

        var sent: [String] { log.sent }
        var kinds: [Diagnostic.Kind] { log.kinds }

        init() throws {
            let log = Log()
            let worker = JobQueue()
            let main = JobQueue()
            self.log = log
            self.worker = worker
            self.main = main
            core = BridgeCore(
                maxMessageSize: 1_048_576,
                onDiagnostic: { log.kinds.append($0.kind) },
                scheduler: MessageScheduler(
                    parse: { worker.add($0) },
                    post: { action in main.add { MainActor.assumeIsolated { action() } } }))
            core.deliver = { text, _, _, completion in
                if text.contains("slimbridge.ping") { log.pings.append(text) } else { log.sent.append(text) }
                completion(true, nil)
            }
            try core.setAllowedOrigins(.origins(["https://app.example"]), forModule: "device")
            try core.setDeliveryAllowedOrigins(.origins(["https://app.example"]))
            core.startPage(token: "page-1", origin: BridgeCoreBacklogTests.origin)
        }

        /// Receives `text`, and returns once the core has queued or dropped
        /// it. The task returns the reply.
        func receive(_ text: String, isMainFrame: Bool = true) async -> Task<String?, any Error> {
            let started = SettledFlag()
            let task = Task<String?, any Error> { @MainActor in
                // `receive` does not suspend before the message is queued, so
                // the flag is seen only after that.
                started.markSettled()
                return await core.receive(text, isMainFrame: isMainFrame, origin: BridgeCoreBacklogTests.origin)
            }
            while !started.isSettled { await Task.yield() }
            return task
        }

        func run() {
            worker.runAll()
            main.runAll()
            // The release of the parsed messages.
            worker.runAll()
        }

        func connect() async throws {
            let reply = await receive(BridgeCoreBacklogTests.hello)
            run()
            let text = try await awaitSettled(reply, "the hello")
            XCTAssertNil(text)
            XCTAssertEqual(sent, [BridgeCoreBacklogTests.helloResult])
            XCTAssertEqual(log.pings, [#"{"id":"native-ping-1","method":"slimbridge.ping"}"#])
            _ = await receive(#"{"id":"native-ping-1","error":{"code":-32601,"message":"Method not found"}}"#)
            run()
            XCTAssertTrue(core.isPageConfirmed)
            log.sent.removeAll()
        }
    }

    // MARK: - The bound

    @MainActor
    func testDropsTheIncomingMessageWhenTheBacklogIsFull() async throws {
        let harness = try Harness()
        try await harness.connect()
        harness.core.backlogSizeLimit = 2 * Self.request(1).utf8.count
        let first = await harness.receive(Self.request(1))
        let second = await harness.receive(Self.request(2))
        let third = await harness.receive(Self.request(3))
        XCTAssertEqual(harness.kinds, [.parseQueueFull])
        let dropped = try await awaitSettled(third, "the dropped message")
        XCTAssertNil(dropped)
        harness.run()
        let firstReply = try await awaitSettled(first, "the first request")
        let secondReply = try await awaitSettled(second, "the second request")
        XCTAssertEqual(firstReply, Self.notFound(1))
        XCTAssertEqual(secondReply, Self.notFound(2))
        XCTAssertEqual(harness.core.backlogByteCount, 0)
        // There is room again.
        let fourth = await harness.receive(Self.request(4))
        harness.run()
        let fourthReply = try await awaitSettled(fourth, "the fourth request")
        XCTAssertEqual(fourthReply, Self.notFound(4))
    }

    @MainActor
    func testBoundsTheNumberOfMessagesToo() async throws {
        let harness = try Harness()
        harness.core.backlogCountLimit = 2
        // An empty message has no size, but takes memory while it waits.
        for _ in 0..<3 { _ = await harness.receive("") }
        XCTAssertEqual(harness.kinds, [.parseQueueFull])
        harness.run()
        XCTAssertEqual(harness.kinds, [.parseQueueFull, .parseError, .parseError])
        XCTAssertEqual(harness.core.backlogCount, 0)
    }

    @MainActor
    func testCountsParsedMessagesWhileTheMainThreadIsBlocked() async throws {
        let harness = try Harness()
        try await harness.connect()
        let size = Self.request(1).utf8.count
        harness.core.backlogSizeLimit = 2 * size
        let first = await harness.receive(Self.request(1))
        _ = await harness.receive(Self.request(2))
        // Parsed, but the main thread is busy and applies nothing.
        harness.worker.runAll()
        XCTAssertEqual(harness.core.backlogByteCount, 2 * size)
        _ = await harness.receive(Self.request(3))
        XCTAssertEqual(harness.kinds, [.parseQueueFull])
        harness.run()
        let reply = try await awaitSettled(first, "the first request")
        XCTAssertEqual(reply, Self.notFound(1))
        XCTAssertEqual(harness.core.backlogByteCount, 0)
    }

    @MainActor
    func testAMessageCountsUntilItIsApplied() async {
        let observed = Observed()
        let core = BridgeCore(maxMessageSize: 1_048_576, onDiagnostic: { _ in
            observed.count = observed.core?.backlogCount
        })
        observed.core = core
        _ = await core.receive("{", isMainFrame: true, origin: Self.origin)
        XCTAssertEqual(observed.count, 1)
        XCTAssertEqual(core.backlogCount, 0)
    }

    @MainActor
    private final class Observed {
        weak var core: BridgeCore?
        var count: Int?
    }

    @MainActor
    func testAMessageAtTheSizeLimitFitsInAnEmptyBacklog() async {
        let limit = 20 * 1_048_576
        let log = Log()
        let core = BridgeCore(maxMessageSize: limit, onDiagnostic: { log.kinds.append($0.kind) })
        let text = "\"" + String(repeating: "a", count: limit - 2) + "\""
        _ = await core.receive(text, isMainFrame: true, origin: Self.origin)
        XCTAssertEqual(log.kinds, [.notAnObject])
    }

    @MainActor
    func testASubframeCannotUseUpTheBacklogOfTheMainFrame() async throws {
        let harness = try Harness()
        try await harness.connect()
        harness.core.backlogCountLimit = 1
        _ = await harness.receive(Self.request(1), isMainFrame: false)
        _ = await harness.receive(Self.request(2), isMainFrame: false)
        XCTAssertEqual(harness.kinds, [.parseQueueFull])
        let main = await harness.receive(Self.request(3))
        XCTAssertEqual(harness.kinds, [.parseQueueFull])
        harness.run()
        let reply = try await awaitSettled(main, "the main frame's request")
        XCTAssertEqual(reply, Self.notFound(3))
    }

    // MARK: - Order

    @MainActor
    func testAppliesMessagesInTheOrderTheyArrived() async throws {
        let harness = try Harness()
        try await harness.connect()
        _ = await harness.receive(#"{"event":"bad"}"#)
        _ = await harness.receive("{")
        _ = await harness.receive("[]")
        harness.worker.runAll()
        XCTAssertEqual(harness.kinds, [])
        XCTAssertTrue(harness.main.runNext())
        XCTAssertEqual(harness.kinds, [.invalidMessage])
        harness.run()
        XCTAssertEqual(harness.kinds, [.invalidMessage, .parseError, .notAnObject])
    }

    @MainActor
    func testReadyWaitsForTheMessagesReceivedBeforeIt() async throws {
        let harness = try Harness()
        _ = await harness.receive(Self.hello)
        harness.core.sendReady()
        harness.core.sendReady()
        XCTAssertEqual(harness.sent, [])
        harness.run()
        XCTAssertEqual(harness.sent, [Self.helloResult, Self.ready])
        // Nothing waits: it goes out at once.
        harness.core.sendReady()
        XCTAssertEqual(harness.sent, [Self.helloResult, Self.ready, Self.ready])
    }

    @MainActor
    func testReadyWaitsForTheMessagesOfSubframesToo() async throws {
        let harness = try Harness()
        _ = await harness.receive("{", isMainFrame: false)
        harness.core.sendReady()
        XCTAssertEqual(harness.sent, [])
        harness.worker.runAll()
        XCTAssertTrue(harness.main.runNext())
        XCTAssertEqual(harness.kinds, [.parseError])
        XCTAssertEqual(harness.sent, [])
        harness.run()
        XCTAssertEqual(harness.sent, [Self.ready])
    }

    @MainActor
    func testReadyGoesOutWhenTheMessageBeforeItIsDropped() async throws {
        let harness = try Harness()
        _ = await harness.receive("{")
        harness.core.sendReady()
        harness.run()
        XCTAssertEqual(harness.kinds, [.parseError])
        XCTAssertEqual(harness.sent, [Self.ready])
    }

    // MARK: - A page that is gone

    @MainActor
    func testAPageChangeDiscardsTheMessagesOfThePageThatIsGone() async throws {
        for parsed in [false, true] {
            let harness = try Harness()
            try await harness.connect()
            let request = await harness.receive(Self.request(1))
            let malformed = await harness.receive("{", isMainFrame: false)
            harness.core.sendReady()
            if parsed { harness.worker.runAll() }
            harness.core.startPage(token: "page-2", origin: Self.origin)
            XCTAssertEqual(harness.core.backlogCount, 0)
            // The waits end before the worker gets to the messages.
            let requestReply = try await awaitSettled(request, "the request of the page that is gone")
            let malformedReply = try await awaitSettled(malformed, "the malformed message")
            XCTAssertNil(requestReply)
            XCTAssertNil(malformedReply)
            _ = await harness.receive(Self.hello)
            harness.run()
            XCTAssertEqual(harness.sent, [Self.helloResult])
            XCTAssertEqual(harness.core.backlogByteCount, 0)
            XCTAssertEqual(harness.kinds, [])
        }
    }

    @MainActor
    func testADetachDiscardsTheWaitingMessages() async throws {
        for parsed in [false, true] {
            let harness = try Harness()
            try await harness.connect()
            let request = await harness.receive(Self.request(1))
            _ = await harness.receive("{")
            if parsed { harness.worker.runAll() }
            harness.core.detach()
            let reply = try await awaitSettled(request, "the request of the detached bridge")
            XCTAssertNil(reply)
            harness.run()
            XCTAssertEqual(harness.sent, [])
            XCTAssertEqual(harness.kinds, [])
        }
    }

    /// The handler starts in the task that waited for the message, which
    /// resumes after the message was applied: the page can go away in between.
    @MainActor
    func testAnAppliedRequestDoesNotStartItsHandlerAfterThePageWentAway() async throws {
        for detaches in [false, true] {
            let harness = try Harness()
            let started = SettledFlag()
            try harness.core.register("device.start") { _ in
                started.markSettled()
                return "1"
            }
            try await harness.connect()
            let request = await harness.receive(#"{"id":"js-1","method":"device.start"}"#)
            harness.run()
            // In the same turn, before the waiting task can resume.
            if detaches {
                harness.core.detach()
            } else {
                harness.core.startPage(token: "page-2", origin: Self.origin)
            }
            let reply = try await awaitSettled(request, "the request of the page that is gone")
            XCTAssertNil(reply)
            XCTAssertFalse(started.isSettled)
        }
    }

    // MARK: - The worker

    @MainActor
    func testTheWorkerParsesTheDeepestMessageOffTheMainThreadAndInOrder() async throws {
        let threads = ThreadLog()
        var scheduler = MessageScheduler.background()
        let parse = scheduler.parse
        scheduler.parse = { job in
            parse {
                threads.record(isMain: Thread.isMainThread)
                job()
            }
        }
        let log = Log()
        let core = BridgeCore(maxMessageSize: 1_048_576, onDiagnostic: { log.kinds.append($0.kind) }, scheduler: scheduler)
        // The message object is the first of the 512 levels.
        let nested = String(repeating: "[", count: 510) + String(repeating: "]", count: 510)
        let deep = #"{"id":"deep","method":"device.none","params":{"a":\#(nested)}}"#
        let texts = [Self.hello] + (1...200).map(Self.request) + [deep]
        let tasks = texts.map { text in
            Task<String?, any Error> { @MainActor in
                await core.receive(text, isMainFrame: true, origin: Self.origin)
            }
        }
        // No transport is installed, so the hello result is the reply. The
        // requests after it are answered as a connected page's, which shows
        // that the hello was applied first.
        for (index, task) in tasks.enumerated() {
            let reply = try await awaitSettled(task, "message \(index)")
            if index == 0 {
                XCTAssertEqual(reply, Self.helloResult)
            } else {
                XCTAssertEqual(reply?.contains(#""code":-32000"#), true, "message \(index): \(reply ?? "no reply")")
            }
        }
        XCTAssertEqual(log.kinds, Array(repeating: .originNotAllowed, count: 201))
        XCTAssertFalse(threads.sawMain)
    }

    private final class ThreadLog: @unchecked Sendable {
        private let lock = NSLock()
        private var main = false

        func record(isMain: Bool) { lock.withLock { main = main || isMain } }

        var sawMain: Bool { lock.withLock { main } }
    }
}
