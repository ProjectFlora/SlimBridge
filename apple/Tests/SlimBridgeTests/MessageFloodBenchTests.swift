import Foundation
import XCTest
@testable import SlimBridge

/// Measures the cost of a flood of maximum-size messages (#316) on the Apple
/// adapter's receive path: three message shapes at the default size limit,
/// delivered through `BridgeCore.receive` on the main thread — the same
/// synchronous `process` (size check, parse, origin check) that WebKit
/// delivery runs in production (`MessageHandler` → `Bridge.receive` →
/// `BridgeCore.receive`) — from an origin on no module's allowlist. The
/// flooding page has completed its handshake and posts to `math.add`, so
/// every message is parsed and then answered -32000; no handler runs.
///
/// Set `SLIMBRIDGE_FLOOD_BENCH=1` to run it; it is skipped otherwise, so CI
/// and normal runs are unaffected (the fuzz tests' env-var pattern). It prints
/// the numbers and asserts nothing about timing: a measurement is not a
/// pass/fail test, and a timing assertion would be flaky. The results are
/// recorded in `docs/threat-model.md` ("Message flooding") and posted on #330.
///
/// The three shapes are the ones #330's first numbers used: one long string,
/// a typical list of small objects, and one object with many members. Each
/// message is built to sit at or just under the 1,048,576-byte limit; the
/// built size and construction print with the numbers.
final class MessageFloodBenchTests: XCTestCase {
    // MARK: - Settings

    /// The default message size limit (spec §10.2): the messages are at it.
    private let limit = 1_048_576

    /// Individually timed messages per shape. 41 matches the first numbers of
    /// #330 (the median of 41 runs).
    private let runs = 41

    /// Messages of one flood: the total UI-thread block time when a page posts
    /// them back to back.
    private let floodCount = 100

    /// Messages parsed before the numbers, so the first-call work does not
    /// skew them.
    private let warmup = 3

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

    /// Collects the diagnostic kinds of a run, to check that every message
    /// took the path the benchmark means to measure.
    private final class DiagnosticBox: @unchecked Sendable {
        private let lock = NSLock()
        private var kinds: [Diagnostic.Kind] = []

        func record(_ kind: Diagnostic.Kind) {
            lock.withLock { kinds.append(kind) }
        }

        var recorded: [Diagnostic.Kind] { lock.withLock { kinds } }
    }

    // MARK: - Test

    @MainActor
    func testFloodCostOnMainThread() async throws {
        guard ProcessInfo.processInfo.environment["SLIMBRIDGE_FLOOD_BENCH"] == "1" else {
            throw XCTSkip("Set SLIMBRIDGE_FLOOD_BENCH=1 to run the flood benchmark (#316)")
        }

        print(
            "[flood-bench] \(ProcessInfo.processInfo.operatingSystemVersionString), \(ProcessInfo.processInfo.activeProcessorCount) cores, \(Self.buildConfiguration); limit \(limit) bytes; \(warmup) warm-up + \(runs) timed runs + \(floodCount)-message flood per shape")

        let diagnostics = DiagnosticBox()
        let core = BridgeCore(maxMessageSize: limit, onDiagnostic: { diagnostics.record($0.kind) })
        try await completeHandshake(core)

        for shape in Shape.allCases {
            try await measure(shape, with: core)
        }

        // Every message must have taken the refusal path: parsed, then
        // answered -32000. A parseError would mean a built message is not the
        // JSON the benchmark means to measure.
        let counts = Dictionary(grouping: diagnostics.recorded, by: { $0 }).mapValues(\.count)
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map { "\($0.key.rawValue): \($0.value)" }
            .joined(separator: ", ")
        print("[flood-bench] diagnostics: \(counts.isEmpty ? "none" : counts)")
        XCTAssertEqual(
            diagnostics.recorded.filter { $0 == .parseError }.count, 0,
            "A message did not parse: the numbers would not measure the receive path")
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

    /// Warms up, times `runs` messages of `shape` one by one, then runs a
    /// flood of `floodCount`, and prints the numbers.
    @MainActor
    private func measure(_ shape: Shape, with core: BridgeCore) async throws {
        let built = (0..<(warmup + runs + floodCount)).map { message(shape: shape, index: $0) }
        let messages = built.map(\.text)
        for text in messages {
            XCTAssertLessThanOrEqual(text.utf8.count, limit, "A message is over the limit")
        }
        // The benchmark measures the receive path, not JSON validity: verify
        // a built message parses, first and last.
        XCTAssertNoThrow(try JSONParser.parse(messages[0]), "The first built message is not valid JSON")
        XCTAssertNoThrow(try JSONParser.parse(messages[messages.count - 1]), "The last built message is not valid JSON")

        for text in messages.prefix(warmup) {
            _ = await core.receive(text, isMainFrame: true, origin: floodOrigin)
        }

        var times: [Double] = []
        times.reserveCapacity(runs)
        for (i, text) in messages.suffix(runs + floodCount).prefix(runs).enumerated() {
            XCTAssertTrue(Thread.isMainThread, "The benchmark must run on the main thread")
            let start = ContinuousClock.now
            let reply = await core.receive(text, isMainFrame: true, origin: floodOrigin)
            times.append(milliseconds(ContinuousClock.now - start))
            if i == 0 {
                try checkRefused(reply)
            }
        }

        var answered = 0
        let floodStart = ContinuousClock.now
        for text in messages.suffix(floodCount) {
            XCTAssertTrue(Thread.isMainThread, "The benchmark must run on the main thread")
            if await core.receive(text, isMainFrame: true, origin: floodOrigin) != nil {
                answered += 1
            }
        }
        let floodTotal = milliseconds(ContinuousClock.now - floodStart)

        XCTAssertEqual(answered, floodCount, "A flooded message got no reply")
        print(
            "[flood-bench] \(shape.rawValue): \(messages[0].utf8.count) bytes (\(built[0].construction)); \(runs) runs: median \(fmt(median(times))) ms, min \(fmt(times.min()!)) ms, max \(fmt(times.max()!)) ms; flood \(floodCount): total \(fmt(floodTotal)) ms, mean \(fmt(floodTotal / Double(floodCount))) ms")
    }

    /// Checks that the first reply refuses the request with -32000: the
    /// benchmark measures the refusal path of the issue.
    @MainActor
    private func checkRefused(_ reply: String?) throws {
        guard let reply else {
            XCTFail("The first flooded message got no reply")
            return
        }
        let value = try JSONParser.parse(reply)
        guard case .object(let members) = value,
              case .object(let error)? = members["error"],
              case .number(let code)? = error["code"]
        else {
            XCTFail("The first reply is not an error response: \(reply)")
            return
        }
        XCTAssertEqual(code, String(ErrorCode.originNotAllowed), "The first reply is not -32000")
    }

    // MARK: - Formatting

    @MainActor
    private func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }

    @MainActor
    private func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    @MainActor
    private func fmt(_ ms: Double) -> String {
        String(format: "%.2f", ms)
    }
}