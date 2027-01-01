import Foundation
import XCTest
@testable import SlimBridge

/// Measures how long a flood of maximum-size messages keeps the main thread
/// busy (#330): three message shapes at the default size limit, received
/// through `BridgeCore.receive` from an origin on no module's allowlist. Every
/// message is parsed and then answered -32000; no handler runs. Each flood
/// runs twice: parsed in place, as before #330, and on the parse worker, as
/// `Bridge` does.
///
/// Set `SLIMBRIDGE_FLOOD_BENCH=1` to run it; it is skipped otherwise. It
/// prints the numbers and asserts nothing about timing: a timing assertion
/// would be flaky. The results are recorded in `docs/threat-model.md`
/// ("Message flooding").
final class MessageFloodBenchTests: XCTestCase {
    // MARK: - Settings

    /// The default message size limit (spec §10.2): the messages are at it.
    private let limit = 1_048_576

    /// Messages of one flood, posted back to back.
    private let floodCount = 100

    /// Whether this run is a debug or a release build: the numbers of a
    /// debug build are not the numbers an app ships with.
    private static let buildConfiguration: String = {
        #if DEBUG
            return "debug build"
        #else
            return "release build"
        #endif
    }()

    /// The origin of the page that completes the handshake, like every page
    /// that calls a module.
    private let pageOrigin = WebOrigin(parsing: "https://example.com")!

    /// The origin of the flooding page: on no module's allowlist, so every
    /// request is answered -32000 after the parse (the issue's scenario).
    private let floodOrigin = WebOrigin(parsing: "https://untrusted.example")!

    /// Times the work on the main thread: from a message's receipt until it is
    /// handed to the scheduler, and the handling of the parsed message. In
    /// place, the first part covers everything.
    @MainActor
    private final class Meter {
        private var receiptStart: ContinuousClock.Instant?
        private(set) var longest: Duration = .zero

        func beginReceipt() { receiptStart = ContinuousClock.now }

        func endReceipt() {
            guard let start = receiptStart else { return }
            receiptStart = nil
            longest = max(longest, ContinuousClock.now - start)
        }

        func time(_ action: @MainActor () -> Void) {
            let start = ContinuousClock.now
            action()
            longest = max(longest, ContinuousClock.now - start)
        }
    }

    // MARK: - Test

    @MainActor
    func testFloodCostOnMainThread() async throws {
        guard ProcessInfo.processInfo.environment["SLIMBRIDGE_FLOOD_BENCH"] == "1" else {
            throw XCTSkip("Set SLIMBRIDGE_FLOOD_BENCH=1 to run the flood benchmark (#330)")
        }
        print(
            "[flood-bench] \(ProcessInfo.processInfo.operatingSystemVersionString), \(ProcessInfo.processInfo.activeProcessorCount) cores, \(Self.buildConfiguration); limit \(limit) bytes; \(floodCount) messages per flood")
        for shape in Shape.allCases {
            try await measure(shape, onWorker: false)
            try await measure(shape, onWorker: true)
        }
    }

    // MARK: - Shapes

    /// One message shape of the benchmark: the three #330's first numbers used.
    private enum Shape: String, CaseIterable {
        case longString = "one long string"
        case objectList = "a typical list of small objects"
        case manyMembers = "one object with many members"
    }

    /// A built message and its construction, for the printed record.
    private struct Built {
        let text: String
        let construction: String
    }

    /// Builds message `index` of `shape`. Every message of a shape has the
    /// same construction; only the request ID differs.
    @MainActor
    private func message(shape: Shape, index: Int) -> Built {
        switch shape {
        case .longString: longStringMessage(index: index)
        case .objectList: objectListMessage(index: index)
        case .manyMembers: manyMembersMessage(index: index)
        }
    }

    /// A request whose `params` is `{"s": "…"}`: one string, padded so the
    /// whole message is exactly `limit` bytes.
    @MainActor
    private func longStringMessage(index: Int) -> Built {
        let prefix = #"{"jsonrpc":"2.0","id":"flood-str-\#(index)","method":"math.add","params":{"s":""#
        let suffix = #""}}"#
        let padding = limit - prefix.utf8.count - suffix.utf8.count
        precondition(padding > 0, "The limit is too small for the envelope")
        let text = prefix + String(repeating: "a", count: padding) + suffix
        return Built(text: text, construction: "one string of \(padding) bytes")
    }

    /// A request whose `params` is `{"items": […]}`: small objects of fixed
    /// width, as many as fit under `limit`.
    @MainActor
    private func objectListMessage(index: Int) -> Built {
        let prefix = #"{"jsonrpc":"2.0","id":"flood-list-\#(index)","method":"math.add","params":{"items":["#
        let suffix = #"]}}"#
        // Fixed-width digits in name and value, so every item has the same
        // size and the count decides the message size.
        func item(_ i: Int) -> String {
            #"{"name":"item-\#(String(format: "%05d", i))","value":\#(100_000 + i),"active":true}"#
        }
        let itemSize = item(0).utf8.count
        let available = limit - prefix.utf8.count - suffix.utf8.count
        // The first item plus (count - 1) items with one comma between.
        let count = (available + 1) / (itemSize + 1)
        var parts: [String] = []
        parts.reserveCapacity(count)
        for i in 0..<count { parts.append(item(i)) }
        let text = prefix + parts.joined(separator: ",") + suffix
        return Built(text: text, construction: "\(count) items of \(itemSize) bytes")
    }

    /// A request whose `params` is one object with as many members of fixed
    /// width as fit under `limit`.
    @MainActor
    private func manyMembersMessage(index: Int) -> Built {
        let prefix = #"{"jsonrpc":"2.0","id":"flood-obj-\#(index)","method":"math.add","params":{"#
        let suffix = "}}"
        func member(_ i: Int) -> String {
            #""m\#(String(format: "%05d", i))":"\#(String(repeating: "v", count: 90))""#
        }
        let memberSize = member(0).utf8.count
        let available = limit - prefix.utf8.count - suffix.utf8.count
        let count = (available + 1) / (memberSize + 1)
        var parts: [String] = []
        parts.reserveCapacity(count)
        for i in 0..<count { parts.append(member(i)) }
        let text = prefix + parts.joined(separator: ",") + suffix
        return Built(text: text, construction: "\(count) members of \(memberSize) bytes")
    }

    // MARK: - Measurement

    /// Completes the handshake, like every page that calls a module: the
    /// flooding below starts from a connected page. Without a transport, the
    /// hello result is not delivered and `receive` returns it.
    @MainActor
    private func completeHandshake(_ core: BridgeCore) async throws {
        let reply = await core.receive(
            #"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#,
            isMainFrame: true, origin: pageOrigin)
        XCTAssertTrue(core.isHandshakeComplete, "The handshake did not complete")
        XCTAssertNotNil(reply, "The hello produced no reply")
    }

    /// Runs one flood of `shape` and prints how long it kept the main thread
    /// busy.
    @MainActor
    private func measure(_ shape: Shape, onWorker: Bool) async throws {
        let meter = Meter()
        var scheduler = MessageScheduler.inPlace
        if onWorker {
            let background = MessageScheduler.background()
            scheduler.parse = { job in
                background.parse(job)
                // The core also hands over the release of a parsed message,
                // from the handling that `post` times.
                MainActor.assumeIsolated { meter.endReceipt() }
            }
            scheduler.post = { action in
                background.post { meter.time(action) }
            }
        }
        let core = BridgeCore(maxMessageSize: limit, onDiagnostic: nil, scheduler: scheduler)
        // Nothing may be dropped: the numbers compare the same work.
        core.backlogSizeLimit = .max
        try await completeHandshake(core)

        let built = (0..<floodCount).map { message(shape: shape, index: $0) }
        for message in built {
            XCTAssertLessThanOrEqual(message.text.utf8.count, limit, "A message is over the limit")
        }

        let origin = floodOrigin
        let start = ContinuousClock.now
        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        // One task per message, as WebKit's message handler makes.
        let tasks = built.map { message in
            Task { @MainActor in
                meter.beginReceipt()
                let reply = await core.receive(message.text, isMainFrame: true, origin: origin)
                if !onWorker { meter.endReceipt() }
                return reply
            }
        }
        var replies: [String?] = []
        for task in tasks { replies.append(await task.value) }
        let busy = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e6
        let total = milliseconds(ContinuousClock.now - start)

        for reply in replies { try checkRefused(reply) }
        print(
            "[flood-bench] \(shape.rawValue), \(built[0].text.utf8.count) bytes (\(built[0].construction)), parsed \(onWorker ? "on the worker" : "in place"): main thread busy \(fmt(busy)) ms in total, \(fmt(milliseconds(meter.longest))) ms at most at a time; flood handled in \(fmt(total)) ms")
    }

    /// Checks that a reply refuses the request with -32000, after the parse.
    @MainActor
    private func checkRefused(_ reply: String?) throws {
        guard let reply else {
            XCTFail("A flooded message got no reply")
            return
        }
        let value = try JSONParser.parse(reply)
        guard case .object(let members) = value,
              case .object(let error)? = members["error"],
              case .number(let code)? = error["code"]
        else {
            XCTFail("A reply is not an error response: \(reply)")
            return
        }
        XCTAssertEqual(code, String(ErrorCode.originNotAllowed), "A reply is not -32000")
    }

    // MARK: - Formatting

    @MainActor
    private func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }

    @MainActor
    private func fmt(_ ms: Double) -> String {
        String(format: "%.2f", ms)
    }
}
