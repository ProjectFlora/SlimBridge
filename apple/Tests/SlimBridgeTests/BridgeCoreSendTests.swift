//
// The core's sending side (native → JS), through a stub transport that
// simulates the page.
//

import Foundation
import os
import XCTest
@testable import SlimBridge

final class BridgeCoreSendTests: XCTestCase {
    // MARK: - Simulated page

    /// A delivery the stub transport reported as failed.
    private struct DeliveryFailure: Error {}

    /// The response the simulated page sends for one request.
    private enum PageResponse {
        case result(JSONValue)
        case error(code: Int32, message: String, data: JSONValue?)
        /// The page receives the request but never answers (a hung method).
        case silent
    }

    /// A clock the tests advance by hand, on top of the real clock: a test
    /// that advances it makes a deadline elapse without waiting, while a test
    /// that never advances it sees the real clock, so timeouts that were
    /// meant to run in real time still do.
    ///
    /// A test that freezes it fixes the instant the clock reads: from then
    /// on, a deadline elapses, and a sleep waiting on one ends, only when the
    /// test advances the clock past it, never on the wall clock.
    private final class TestClock: SlimBridgeClock, @unchecked Sendable {
        private struct State {
            /// The manual advance, on top of the real clock.
            var offset: Duration = .zero
            /// The instant the clock was frozen at, or `nil` while it follows
            /// the real clock.
            var frozenAt: ContinuousClock.Instant?
            /// The sleeps that wait on a frozen clock.
            var sleepers: [(ContinuousClock.Instant, CheckedContinuation<Void, Never>)] = []

            /// The instant the clock reads: the frozen instant, or the real
            /// clock, plus the manual advance.
            var now: ContinuousClock.Instant {
                (frozenAt ?? ContinuousClock().now).advanced(by: offset)
            }

            /// Appends the sleeper under the lock, and returns whether it did:
            /// when the advance that runs while it registers already brought
            /// its deadline into the past, the sleeper is not appended, and
            /// the caller ends it at once. The check and the append are one
            /// step under the lock, so the sleeper can never be registered
            /// after the advance that ends it, which would wait forever —
            /// cancellation does not resume a checked continuation.
            mutating func registerSleeper(
                _ deadline: ContinuousClock.Instant,
                _ continuation: CheckedContinuation<Void, Never>
            ) -> Bool {
                guard deadline > now else { return false }
                sleepers.append((deadline, continuation))
                return true
            }

            /// Removes the sleeps whose deadlines have arrived, so that the
            /// caller resumes them.
            mutating func endedSleepers() -> [(ContinuousClock.Instant, CheckedContinuation<Void, Never>)] {
                let instant = now
                let ended = sleepers.filter { $0.0 <= instant }
                sleepers.removeAll { $0.0 <= instant }
                return ended
            }
        }

        private let state = OSAllocatedUnfairLock<State>(initialState: State())

        var now: ContinuousClock.Instant {
            state.withLock { $0.now }
        }

        func sleep(until deadline: ContinuousClock.Instant) async {
            // A frozen clock does not run in real time: the sleep ends only
            // when an advance brings the deadline into the past.
            if state.withLock({ $0.frozenAt != nil }) {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let registered = state.withLock { $0.registerSleeper(deadline, continuation) }
                    // The deadline arrived while this sleep registered: end
                    // it at once instead of waiting for an advance that may
                    // never come. It is not in the list, so nothing resumes
                    // it a second time.
                    if !registered {
                        continuation.resume()
                    }
                }
                return
            }
            // A deadline that has passed: the sleep runs for nothing.
            guard state.withLock({ deadline > $0.now }) else { return }
            try? await ContinuousClock().sleep(for: state.withLock { deadline - $0.now })
        }

        /// Freezes the clock, so that a deadline elapses, and a sleep ends,
        /// only on a manual advance. A sleep whose deadline the freeze brings
        /// into the past ends at once.
        func freeze() {
            let ended = state.withLock { s in
                s.frozenAt = ContinuousClock().now
                return s.endedSleepers()
            }
            for sleeper in ended {
                sleeper.1.resume()
            }
        }

        /// Advances the clock, so that a deadline elapses, and the sleeps that
        /// wait on a frozen clock end.
        func advance(by duration: Duration) {
            let ended = state.withLock { s in
                s.offset += duration
                return s.endedSleepers()
            }
            for sleeper in ended {
                sleeper.1.resume()
            }
        }
    }

    /// Records what the transport hands to the page, in order.
    @MainActor
    private final class Transport {
        private(set) var delivered: [JSONValue] = []
        /// The delivered messages the page received, in order: a failed
        /// delivery, or one to a page without a receive function, is in
        /// `delivered` but not here.
        private(set) var received: [JSONValue] = []
        private(set) var callIds: [String?] = []
        /// The IDs of the pings of the connection check (spec §13.4). They are
        /// kept apart from `delivered`: `connect()` answers them.
        private(set) var pings: [String] = []
        /// Whether the page still has a receive function.
        var missingReceiver = false
        private(set) var failOnMissingReceivers: [Bool] = []
        /// Makes the next delivery fail.
        var failsNext = false
        /// Holds the next delivery's completion, for a delivery that finishes late.
        var holdsNext = false
        private var heldCompletion: (@MainActor (Bool, (any Error)?) -> Void)?
        private var heldMessage: JSONValue?
        var onMessage: (@MainActor (String) -> Void)?

        func install(into core: BridgeCore) {
            core.deliver = { [weak self] text, callId, failOnMissingReceiver, completion in
                guard let self else { return }
                let message = (try? JSONParser.parse(text)) ?? .null
                if case .object(let members) = message, members["method"] == "slimbridge.ping",
                   case .string(let id)? = members["id"] {
                    if self.missingReceiver {
                        completion(false, DeliveryFailure())
                    } else {
                        self.pings.append(id)
                        completion(true, nil)
                    }
                    return
                }
                self.delivered.append(message)
                self.callIds.append(callId)
                self.failOnMissingReceivers.append(failOnMissingReceiver)
                if self.missingReceiver {
                    // Like the delivery script: a failed delivery only when
                    // `failOnMissingReceiver` is set; otherwise a silent
                    // no-op, and the page never sees the message.
                    if failOnMissingReceiver {
                        completion(false, DeliveryFailure())
                    } else {
                        completion(true, nil)
                    }
                    return
                }
                if self.holdsNext {
                    self.holdsNext = false
                    self.heldCompletion = completion
                    self.heldMessage = message
                    return
                }
                if self.failsNext {
                    self.failsNext = false
                    completion(false, DeliveryFailure())
                    return
                }
                self.received.append(message)
                completion(true, nil)
                self.onMessage?(text)
            }
        }

        /// Releases the held completion, so that the late delivery finishes.
        func releaseHeld(succeeded: Bool) {
            if succeeded, let heldMessage {
                received.append(heldMessage)
            }
            heldMessage = nil
            heldCompletion?(succeeded, succeeded ? nil : DeliveryFailure())
            heldCompletion = nil
        }
    }

    @MainActor
    private final class DiagnosticLog {
        var items: [Diagnostic] = []
        /// Runs after each diagnostic is recorded.
        var onItem: ((Diagnostic) -> Void)?
    }

    /// Drives the core: a stub transport, a simulated page, the diagnostics,
    /// and a clock the tests advance by hand.
    @MainActor
    private final class Harness {
        let core: BridgeCore
        let transport: Transport
        let testClock: TestClock
        private let log: DiagnosticLog

        /// The methods the simulated page registered, by name. An absent
        /// method makes the page answer -32601, like the JS bridge.
        var pageMethods: [String: @MainActor (JSONValue?) -> PageResponse] = [:]

        init(maxMessageSize: Int = 1_048_576, delivery: AllowedOrigins? = .anyOrigin) {
            let log = DiagnosticLog()
            self.log = log
            testClock = TestClock()
            core = BridgeCore(
                maxMessageSize: maxMessageSize,
                onDiagnostic: { [log] diagnostic in
                    log.items.append(diagnostic)
                    log.onItem?(diagnostic)
                },
                clock: testClock)
            transport = Transport()
            transport.install(into: core)
            if let delivery {
                // Delivery is closed by default (spec §12.1). The suite's
                // tests drive delivery without a web view, so no page origin
                // is recorded: `.anyOrigin` (the default here) allows it,
                // opaque origins included. The gate's own tests pass another
                // value and record a page origin with `startPage`.
                try! core.setDeliveryAllowedOrigins(delivery)
            }
            transport.onMessage = { [core, self] text in
                Self.pageResponds(to: text, pageMethods: self.pageMethods, core: core)
            }
        }

        var diagnostics: [Diagnostic] { log.items }

        var kinds: [Diagnostic.Kind] { diagnostics.map(\.kind) }

        /// A callback that runs after each diagnostic is recorded.
        var onDiagnosticItem: ((Diagnostic) -> Void)? {
            get { log.onItem }
            set { log.onItem = newValue }
        }

        /// The text of the hello the page sends.
        static let hello = #"{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}"#

        /// The result of `hello`.
        static let helloResult: JSONValue = ["id": "js-1", "result": ["version": 1]]

        /// Runs in the turn in which the answer to the ping flushes the
        /// queue, right before it.
        var beforePingAnswer: (@MainActor () -> Void)?

        /// Completes the page's handshake, like the page does, answers the
        /// ping that follows the hello result, and checks that
        /// the page got exactly one response to its hello (spec §4): over the
        /// delivery channel, or, when that did not reach the page, as the
        /// reply.
        ///
        /// - Returns: the reply, or `nil` when there was none.
        @discardableResult
        func connect(file: StaticString = #filePath, line: UInt = #line) async throws -> String? {
            let receivedBefore = transport.received.count
            let pingsBefore = transport.pings.count
            let reply = await core.receive(Self.hello, isMainFrame: true, origin: nil)
            let replied = try reply.map { try JSONParser.parse($0) }
            if let replied {
                XCTAssertEqual(replied, Self.helloResult, "The reply is not the hello result", file: file, line: line)
            }
            let responses = transport.received.dropFirst(receivedBefore).filter { $0 == Self.helloResult }.count
                + (replied == nil ? 0 : 1)
            XCTAssertEqual(responses, 1, "The page got \(responses) responses to its hello", file: file, line: line)
            if let ping = transport.pings.dropFirst(pingsBefore).last {
                // `receive` does not suspend before the message is applied.
                beforePingAnswer?()
                let answer = await core.receive(
                    ProtocolRules.errorResponse(id: ping, error: BridgeError(
                        code: ErrorCode.methodNotFound, message: "Method not found: slimbridge.ping")),
                    isMainFrame: true, origin: nil)
                XCTAssertNil(answer, file: file, line: line)
            }
            return reply
        }

        /// Answers a delivered request, like the page's bridge would: through
        /// the message channel, on the main actor.
        private static func pageResponds(
            to text: String, pageMethods: [String: @MainActor (JSONValue?) -> PageResponse], core: BridgeCore
        ) {
            guard let value = try? JSONParser.parse(text), case .object(let members) = value,
                  !members.keys.contains("result"), !members.keys.contains("error"),
                  case .string(let id)? = members["id"],
                  case .string(let method)? = members["method"] else {
                // Events and the hello result the page received: the page
                // bridge answers neither here.
                return
            }
            let response: String
            if let handler = pageMethods[method] {
                switch handler(members["params"]) {
                case .result(let value):
                    response = ProtocolRules.successResponse(id: id, resultText: value.jsonText)
                case .error(let code, let message, let data):
                    response = ProtocolRules.errorResponse(
                        id: id, error: BridgeError(code: code, message: message, data: data))
                case .silent:
                    return
                }
            } else {
                // A method the page did not register: -32601, like the JS bridge.
                response = ProtocolRules.errorResponse(
                    id: id,
                    error: BridgeError(code: ErrorCode.methodNotFound, message: "Method not found: \(method)"))
            }
            Task { @MainActor in
                _ = await core.receive(response, isMainFrame: true, origin: nil)
            }
        }
    }

    // MARK: - Helpers

    /// The object of the delivered message `index`, or `nil` if there is none.
    @MainActor
    private func delivered(_ harness: Harness, _ index: Int) -> [JSONValue.Key: JSONValue]? {
        guard harness.transport.delivered.indices.contains(index) else { return nil }
        guard case .object(let object) = harness.transport.delivered[index] else { return nil }
        return object
    }

    /// `object[name]` as a string, or `nil` if it is absent or not a string.
    @MainActor
    private func stringMember(_ object: [JSONValue.Key: JSONValue]?, _ name: String) -> String? {
        guard case .string(let text)? = object?[JSONValue.Key(name)] else { return nil }
        return text
    }

    /// Waits until the core's queue holds `count` messages (spec §13.6), or
    /// fails: an explicit registration signal, so that a test can rely on a
    /// call being queued instead of assuming it after a yield.
    @MainActor
    private func waitForQueued(_ harness: Harness, _ count: Int) async {
        let clock = ContinuousClock()
        let limit = clock.now.advanced(by: .seconds(5))
        while harness.core.queuedMessageCount != count {
            guard clock.now < limit else {
                return XCTFail("The queue holds \(harness.core.queuedMessageCount) message(s); expected \(count)")
            }
            await Task.yield()
        }
    }

    /// Waits until the core's current page holds `count` outstanding calls,
    /// or fails: the same explicit registration signal for a call the core
    /// has already sent, so that a test can rely on the call being
    /// outstanding before it resets the page.
    @MainActor
    private func waitForOutstanding(_ harness: Harness, _ count: Int) async {
        let clock = ContinuousClock()
        let limit = clock.now.advanced(by: .seconds(5))
        while harness.core.outstandingCallCount != count {
            guard clock.now < limit else {
                return XCTFail("The page holds \(harness.core.outstandingCallCount) outstanding call(s); expected \(count)")
            }
            await Task.yield()
        }
    }

    /// Runs `math.add` on `harness`, with no timeout. The call is made in a
    /// task that the caller cancels on cleanup, and its await is bounded with
    /// the shared `awaitSettled`: a timeout-disabled call never settles on
    /// its own, so a regression must fail the test within the test deadline
    /// instead of hanging the CI job.
    @MainActor
    private func callMathAdd(_ harness: Harness, params: JSONValue? = nil) async throws -> JSONValue {
        let call = Task { @MainActor in
            try await harness.core.call("math.add", params: params, timeout: .zero)
        }
        defer { call.cancel() }
        return try await awaitSettled(call, "the math.add call")
    }

    // MARK: - Hello result on the delivery channel

    @MainActor
    func testTheHelloResultGoesOnTheDeliveryChannel() async throws {
        let harness = Harness()
        let reply = try await harness.connect()
        // The hello result went over the delivery channel, ahead of anything else.
        XCTAssertEqual(harness.transport.delivered.count, 1)
        XCTAssertEqual(delivered(harness, 0), ["id": "js-1", "result": ["version": 1]])
        // It is the hello's only response (spec §4): the page received it,
        // so there is no reply.
        XCTAssertNil(reply)
        // It is not a request, so it settles nothing.
        XCTAssertEqual(harness.transport.callIds, [nil])
        XCTAssertEqual(harness.transport.failOnMissingReceivers, [true])
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testTheHelloResultIsTheReplyWhenThePageHasNoReceiveFunction() async throws {
        let harness = Harness()
        harness.transport.missingReceiver = true
        // The delivery fails, so the result goes back as the reply instead,
        // and the failed delivery is reported.
        let reply = try await harness.connect()
        XCTAssertNotNil(reply)
        XCTAssertEqual(harness.transport.received, [])
        // The hello result, and the ping after it.
        XCTAssertEqual(harness.kinds, [.deliveryError, .deliveryError])
        XCTAssertTrue(harness.core.hasCheckFailed)
        XCTAssertTrue(harness.core.isHandshakeComplete)
    }

    @MainActor
    func testTheHelloResultIsTheReplyWhenItsDeliveryFails() async throws {
        let harness = Harness()
        harness.transport.failsNext = true
        let reply = try await harness.connect()
        XCTAssertNotNil(reply)
        XCTAssertEqual(harness.kinds, [.deliveryError])
    }

    @MainActor
    func testTheHelloWaitsForItsResultsDelivery() async throws {
        for succeeded in [true, false] {
            let harness = Harness()
            harness.transport.holdsNext = true
            let hello = Task { @MainActor () async throws -> String? in
                await harness.core.receive(Harness.hello, isMainFrame: true, origin: nil)
            }
            defer { hello.cancel() }
            // Observed explicitly: the hello result was handed to the
            // transport, and its delivery has not finished.
            let clock = ContinuousClock()
            let limit = clock.now.advanced(by: .seconds(5))
            while harness.transport.delivered.isEmpty {
                guard clock.now < limit else { return XCTFail("The hello result was not delivered") }
                await Task.yield()
            }
            XCTAssertTrue(harness.core.isHandshakeComplete)
            // The reply is decided only when the delivery finishes.
            harness.transport.releaseHeld(succeeded: succeeded)
            let reply = try await awaitSettled(hello, "the hello")
            if succeeded {
                XCTAssertNil(reply)
                XCTAssertEqual(harness.kinds, [])
            } else {
                XCTAssertEqual(try reply.map { try JSONParser.parse($0) }, Harness.helloResult)
                XCTAssertEqual(harness.kinds, [.deliveryError])
            }
        }
    }

    @MainActor
    func testLeavingThePageEndsTheWaitForAStalledHelloResult() async throws {
        let leaves: [(String, @MainActor (BridgeCore) -> Void)] = [
            ("a new page", { $0.startPage(token: "next-page") }),
            ("detach", { $0.detach() }),
        ]
        for (name, leave) in leaves {
            let harness = Harness()
            // The delivery stalls: its completion is held and never called
            // unless released.
            harness.transport.holdsNext = true
            let hello = Task { @MainActor () async throws -> String? in
                await harness.core.receive(Harness.hello, isMainFrame: true, origin: nil)
            }
            defer { hello.cancel() }
            let clock = ContinuousClock()
            let limit = clock.now.advanced(by: .seconds(5))
            while harness.transport.delivered.isEmpty {
                guard clock.now < limit else { return XCTFail("The hello result was not delivered (\(name))") }
                await Task.yield()
            }
            // Leaving the page ends the wait, with no reply: no reply can
            // reach the page that was left.
            leave(harness.core)
            let reply = try await awaitSettled(hello, "the hello after \(name)")
            XCTAssertNil(reply, name)
            // A late completion resumes nothing a second time.
            harness.transport.releaseHeld(succeeded: false)
        }
    }

    @MainActor
    func testTheResultOfALaterHelloGoesOnTheDeliveryChannelToo() async throws {
        let harness = Harness()
        try await harness.connect()
        // Like the first one: a reply could arrive after the ping that
        // follows the result.
        let reply = try await harness.connect()
        XCTAssertNil(reply)
        XCTAssertEqual(harness.transport.delivered, [Harness.helloResult, Harness.helloResult])
        XCTAssertEqual(harness.transport.pings, ["native-ping-1", "native-ping-2"])
    }

    // MARK: - Queue and flush

    @MainActor
    func testQueuesCallsAndEventsUntilTheHandshakeAndFlushesThemInOrder() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { params in
            guard case .object(let members)? = params,
                  case .number(let a)? = members["a"], case .number(let b)? = members["b"],
                  let a = Int(a), let b = Int(b) else {
                return .error(code: ErrorCode.invalidParams, message: "Invalid params", data: nil)
            }
            return .result(.number(String(a + b)))
        }
        // Made before the handshake: both wait in the queue, in the order made.
        try harness.core.emit("page.changed", data: ["n": 1])
        let call = Task { @MainActor in
            try await harness.core.call("math.add", params: ["a": 1, "b": 2], timeout: .zero)
        }
        // Observed explicitly: the call is queued behind the event, so the
        // flush below sends a queued call. A bare yield would not guarantee
        // that: if the call task started after the hello, it would take the
        // immediate-send path, and this test would pass even if flushing
        // queued calls were broken.
        await waitForQueued(harness, 2)
        // Nothing is sent until the handshake completes.
        XCTAssertEqual(harness.transport.delivered.count, 0)
        try await harness.connect()
        // The hello result, then the queued messages, in the order made.
        XCTAssertEqual(delivered(harness, 0), ["id": "js-1", "result": ["version": 1]])
        XCTAssertEqual(delivered(harness, 1), ["event": "page.changed", "data": ["n": 1]])
        XCTAssertEqual(delivered(harness, 2), ["id": "native-1", "method": "math.add", "params": ["a": 1, "b": 2]])
        XCTAssertEqual(harness.transport.callIds, [nil, nil, "native-1"])
        // Bounded: if a regression leaves the call queued after the hello,
        // the transport assertions above fail but the test would still hang
        // here on the `.zero` timeout, so the wait is bounded like every
        // other await of a call the test expects to settle.
        let result = try await awaitSettled(call, "the FIFO call")
        XCTAssertEqual(result, 3)
    }

    @MainActor
    func testAMessageMadeByADiagnosticCallbackDuringAFlushJoinsTheQueue() async throws {
        let harness = Harness()
        // Two events are made before the handshake: they wait in the queue, in
        // the order made.
        try harness.core.emit("event.first", data: nil)
        try harness.core.emit("event.third", data: nil)
        // The hello result's delivery fails synchronously, which reports a
        // diagnostic; the callback makes another event while the page is not
        // confirmed yet, although its handshake is complete.
        harness.transport.failsNext = true
        harness.onDiagnosticItem = { [weak harness] diagnostic in
            guard diagnostic.kind == .deliveryError else { return }
            try? harness?.core.emit("event.second", data: nil)
        }
        try await harness.connect()
        // The callback's event joins the queue and is delivered after the events
        // that were already queued, keeping the FIFO order of spec §13.6.
        XCTAssertEqual(harness.transport.delivered.count, 4)
        XCTAssertEqual(delivered(harness, 0), ["id": "js-1", "result": ["version": 1]])
        XCTAssertEqual(delivered(harness, 1), ["event": "event.first"])
        XCTAssertEqual(delivered(harness, 2), ["event": "event.third"])
        XCTAssertEqual(delivered(harness, 3), ["event": "event.second"])
    }

    @MainActor
    func testACallAfterTheHandshakeIsSentImmediately() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .result(3) }
        try await harness.connect()
        let result = try await callMathAdd(harness, params: ["a": 1, "b": 2])
        XCTAssertEqual(result, 3)
        XCTAssertEqual(delivered(harness, 1), ["id": "native-1", "method": "math.add", "params": ["a": 1, "b": 2]])
        // An event made after the handshake goes out, too.
        try harness.core.emit("page.changed", data: nil)
        XCTAssertEqual(delivered(harness, 2), ["event": "page.changed"])
    }

    // MARK: - Queue bound (spec §13.6)

    /// The data string that makes an event's JSON text exactly `bytes` long:
    /// `{"event":"<name>","data":"<n a's>"}` is 22 + name.count + n bytes.
    private func paddedData(_ name: String, _ bytes: Int) -> JSONValue {
        .string(String(repeating: "a", count: bytes - 22 - name.count))
    }

    @MainActor
    func testTheQueueBoundDropsAnEventThatDoesNotFit() async throws {
        let harness = Harness()
        harness.core.queueSizeLimit = 100
        // An event whose text is exactly 100 bytes: it fits an empty queue (0 + 100 <= 100).
        try harness.core.emit("e.first", data: paddedData("e.first", 100))
        XCTAssertEqual(harness.core.queuedByteCount, 100)
        XCTAssertEqual(harness.core.queuedMessageCount, 1)
        // The next event does not fit (100 + 29 > 100): it is dropped and reported, and never queued.
        try harness.core.emit("e.over", data: .string("a"))
        XCTAssertEqual(harness.core.queuedByteCount, 100, "the dropped event does not change the total")
        XCTAssertEqual(harness.core.queuedMessageCount, 1)
        XCTAssertEqual(harness.kinds, [.eventDropped])
        // The event that fit is still sent at the flush.
        _ = try await harness.connect()
        XCTAssertEqual(stringMember(delivered(harness, 1), "event"), "e.first")
    }

    @MainActor
    func testTheQueueBoundRejectsACallThatDoesNotFit() async throws {
        let harness = Harness()
        harness.core.queueSizeLimit = 100
        try harness.core.emit("e.filler", data: paddedData("e.filler", 100))
        XCTAssertEqual(harness.core.queuedByteCount, 100)
        // A call that does not fit in the full queue rejects with -32004 and is never queued.
        let call = Task { @MainActor in
            try await harness.core.call("math.add", params: ["a": 1], timeout: .zero)
        }
        defer { call.cancel() }
        do {
            _ = try await awaitSettled(call, "the rejected call")
            XCTFail("The call should have been rejected")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.notConnected)
        }
        XCTAssertEqual(harness.core.queuedByteCount, 100, "the rejected call was never queued")
        XCTAssertEqual(harness.core.queuedMessageCount, 1)
    }

    @MainActor
    func testTheQueueBoundTotalGoesDownOnFlush() async throws {
        let harness = Harness()
        harness.core.queueSizeLimit = 200
        try harness.core.emit("e.a", data: paddedData("e.a", 100))
        try harness.core.emit("e.b", data: paddedData("e.b", 100))
        XCTAssertEqual(harness.core.queuedByteCount, 200)
        _ = try await harness.connect()
        XCTAssertEqual(harness.core.queuedByteCount, 0, "the flush emptied the queue and the total")
    }

    @MainActor
    func testTheQueueBoundCountsTheUnsentBatchDuringAFlush() async throws {
        let harness = Harness(delivery: .origins(["https://app.example"]))
        // A page whose origin is not allowed: the flush refuses its queued
        // events one by one, and each refusal reports a diagnostic.
        harness.core.startPage(token: "p", origin: Self.evilOrigin)
        harness.core.queueSizeLimit = 200
        // Two events fill the bound exactly: 100 bytes each.
        try harness.core.emit("e.first", data: paddedData("e.first", 100))
        try harness.core.emit("e.second", data: paddedData("e.second", 100))
        XCTAssertEqual(harness.core.queuedByteCount, 200)
        // A one-shot diagnostic callback, like a diagnostics panel that
        // forwards what it sees: on the first refusal, while the flush still
        // holds the unsent second entry, it makes an event larger than the
        // capacity the first entry's departure frees. The second entry still
        // holds its 100 bytes of the bound, so the event does not fit and is
        // dropped (spec §13.6).
        let big = paddedData("e.big", 200)
        var fired = false
        harness.onDiagnosticItem = { [weak harness] diagnostic in
            guard !fired, diagnostic.kind == .deliveryOriginNotAllowed else { return }
            fired = true
            try? harness?.core.emit("e.big", data: big)
        }
        _ = try await harness.connect()
        // The refusal of the first event, the drop of the event that did not
        // fit, then the refusal of the second.
        XCTAssertEqual(harness.kinds, [.deliveryOriginNotAllowed, .eventDropped, .deliveryOriginNotAllowed])
        XCTAssertEqual(harness.core.queuedByteCount, 0, "the flush drained the queue and the total")
        // Only the hello result went out: neither queued event nor the big one.
        XCTAssertEqual(harness.transport.delivered.count, 1)
    }

    @MainActor
    func testTheUnsentTailIsSettledWhenThePageEndsMidDrain() async throws {
        // The ways a page can end while the flush drains its queue: the
        // bridge is detached, or the page goes away. A diagnostic callback of
        // a refusal runs the end synchronously, while the drain still holds
        // the batch's unsent entries: they belong to the page that is gone,
        // never to its replacement.
        let ends: [(String, String, @MainActor (BridgeCore) -> Void)] = [
            ("detach", "the bridge was detached", { $0.detach() }),
            ("a new page", "the page went away", { $0.startPage(token: "next-page") }),
        ]
        for (_, reason, end) in ends {
            let harness = Harness(delivery: .origins(["https://app.example"]))
            // A page whose origin is not allowed: the flush refuses its queued
            // messages one by one, and each refusal reports a diagnostic.
            harness.core.startPage(token: "p", origin: Self.evilOrigin)
            harness.core.queueSizeLimit = 1000
            try harness.core.emit("e.first", data: paddedData("e.first", 100))
            // A call and another event wait behind it: both are still unsent
            // when the first refusal's diagnostic callback ends the page.
            let call = Task { @MainActor in
                try await harness.core.call("math.add", params: ["a": 1], timeout: .zero)
            }
            defer { call.cancel() }
            await waitForQueued(harness, 2)
            try harness.core.emit("e.second", data: paddedData("e.second", 100))
            // One-shot diagnostic callback: on the first refusal, mid-drain,
            // it ends the page.
            var fired = false
            harness.onDiagnosticItem = { [weak harness] diagnostic in
                guard !fired, diagnostic.kind == .deliveryOriginNotAllowed, let harness else { return }
                fired = true
                end(harness.core)
            }
            _ = try await harness.connect()
            // The first event was refused; the unsent tail got the gone page's
            // treatment: the call settled, the event dropped and reported.
            XCTAssertEqual(harness.kinds, [.deliveryOriginNotAllowed, .eventDropped])
            XCTAssertEqual(harness.diagnostics.last?.message, "Dropped the event e.second: \(reason)")
            // The replacement page's total is zero: the drain charged nothing
            // to it, and the gone page's bytes left with it (spec §13.6).
            XCTAssertEqual(harness.core.queuedByteCount, 0, "the drain left the new page's total alone")
            // The queued call was settled with Not connected: its response can
            // no longer arrive.
            do {
                _ = try await awaitSettled(call, "the queued call")
                XCTFail("The call should have been settled")
            } catch let error as BridgeError {
                XCTAssertEqual(error.code, ErrorCode.notConnected)
                XCTAssertEqual(error.message, "Not connected: \(reason)")
            }
            // Only the hello result went out: no queued message reached the page.
            XCTAssertEqual(harness.transport.delivered.count, 1)
        }
    }

    @MainActor
    func testTheQueueBoundTotalGoesDownOnTimeout() async throws {
        let harness = Harness()
        harness.core.queueSizeLimit = 200
        let call = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .milliseconds(50))
        }
        defer { call.cancel() }
        await waitForQueued(harness, 1)
        XCTAssertGreaterThan(harness.core.queuedByteCount, 0, "the call is queued while it waits")
        do {
            _ = try await awaitSettled(call, "the timed-out call")
            XCTFail("The call should have timed out")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.timeout)
        }
        XCTAssertEqual(harness.core.queuedByteCount, 0, "the timed-out call left the queue and the total")
    }

    @MainActor
    func testTheQueueBoundTotalGoesDownWhenThePageGoesAway() async throws {
        let harness = Harness()
        harness.core.queueSizeLimit = 200
        try harness.core.emit("e.a", data: paddedData("e.a", 100))
        XCTAssertEqual(harness.core.queuedByteCount, 100)
        // A new page discards the old queue: the new page starts with an empty total.
        harness.core.startPage(token: "next-page")
        XCTAssertEqual(harness.core.queuedByteCount, 0)
    }

    @MainActor
    func testTheQueueBoundIsTheLargerOf16MiBAndMaxMessageSize() async throws {
        let maxMessageSize = 17 * 1024 * 1024
        let harness = Harness(maxMessageSize: maxMessageSize)
        // The bound is the larger of 16 MiB and the message size limit.
        XCTAssertEqual(harness.core.queueSizeLimit, maxMessageSize)
        // A single message over 16 MiB, within maxMessageSize, is queued, not dropped:
        // a fixed 16 MiB bound would refuse it.
        let bytes = 16 * 1024 * 1024 + 1024
        try harness.core.emit("e.big", data: paddedData("e.big", bytes))
        XCTAssertEqual(harness.core.queuedByteCount, bytes)
        XCTAssertEqual(harness.kinds, [], "nothing was dropped or reported")
    }

    @MainActor
    func testTheQueueOverflowReportDoesNotReenter() throws {
        let harness = Harness()
        harness.core.queueSizeLimit = 100
        try harness.core.emit("e.first", data: paddedData("e.first", 100)) // the queue now holds exactly the bound
        XCTAssertEqual(harness.core.queuedByteCount, 100)
        // A diagnostics hook that forwards every diagnostic to the page as an
        // event, as a diagnostics panel does: the forwarded event meets the same
        // full queue. Without the guard its drop is reported too and the hook
        // reenters without end, ending in a stack overflow the process cannot
        // survive. The counter bounds the reentry so a regression fails the test.
        var reports = 0
        harness.onDiagnosticItem = { [weak harness] _ in
            reports += 1
            if reports <= 10 {
                try? harness?.core.emit("diagnostics.reported", data: .string("a"))
            }
        }
        try harness.core.emit("e.over", data: .string("a")) // does not fit: dropped and reported once
        XCTAssertEqual(reports, 1, "the hook ran once; the forwarded event was not reported again")
        XCTAssertEqual(harness.kinds, [.eventDropped])
        XCTAssertEqual(harness.core.queuedByteCount, 100, "the dropped event and the hook event never joined the queue")
        // The guard ends with the report: a later overflow is reported again.
        harness.onDiagnosticItem = nil
        try harness.core.emit("e.over2", data: .string("a"))
        XCTAssertEqual(harness.kinds.count, 2)
        XCTAssertEqual(harness.core.queuedByteCount, 100)
    }

    // MARK: - Timeout

    @MainActor
    func testATimeoutWhileQueuedEndsTheCallBeforeItIsSent() async throws {
        let harness = Harness()
        // Queued, and its timeout runs from when it was made, even before it is
        // sent. The call is made in a task that is cancelled on cleanup and
        // awaited with the shared `awaitSettled`: the production timer ends the
        // call, but a broken timer must fail the test within the test deadline
        // instead of stalling CI.
        let queued = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .milliseconds(50))
        }
        defer { queued.cancel() }
        do {
            _ = try await awaitSettled(queued, "the queued call")
            XCTFail("The call should have timed out")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.timeout)
        }
        // The queue is empty now, so the flush sends nothing but the hello result.
        try await harness.connect()
        XCTAssertEqual(harness.transport.delivered.count, 1)
        XCTAssertEqual(delivered(harness, 0), ["id": "js-1", "result": ["version": 1]])
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testAnExpiredQueuedCallIsSettledWithoutBeingSentWhenHelloWinsTheRace() async throws {
        let harness = Harness()
        // The test clock does not run: frozen before the call, its 5 ms
        // deadline, fixed when the call is made, elapses only when the hello
        // callback advances it past, never on the wall clock, so the
        // timeout's settlement job cannot end the call before the flush.
        harness.testClock.freeze()
        // A 5 ms timeout: the call is made before the handshake, so it
        // waits in the queue, and its timeout waits on the frozen clock.
        let call = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .milliseconds(5))
        }
        // Observed explicitly: the call is registered in the queue, and the
        // handshake is not complete, so the request was not sent.
        await waitForQueued(harness, 1)
        XCTAssertEqual(harness.transport.delivered.count, 0)
        // The answer to the ping flushes the queue in the turn it arrives in:
        // advancing the clock right before it makes the deadline elapse
        // before the flush, without yielding to the timeout's settlement job,
        // which can only run after the turn.
        harness.beforePingAnswer = { [clock = harness.testClock] in
            clock.advance(by: .milliseconds(10))
        }
        try await harness.connect()
        // The flush settled the expired call; the await is bounded.
        do {
            _ = try await awaitSettled(call, "the expired queued call")
            XCTFail("The call should have timed out")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.timeout)
        }
        // The page received the hello result, but never the request.
        XCTAssertEqual(harness.transport.callIds, [nil])
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testATimeoutAfterTheSendEndsTheCallAndADelayedResponseIsDropped() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .silent }
        try await harness.connect()
        // The production timer ends the call, but a broken timer must fail the
        // test within the test deadline instead of stalling CI: the call is made
        // in a task that is cancelled on cleanup and awaited with the shared
        // `awaitSettled`.
        let sent = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .milliseconds(50))
        }
        defer { sent.cancel() }
        do {
            _ = try await awaitSettled(sent, "the sent call")
            XCTFail("The call should have timed out")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.timeout)
        }
        // The delayed response matches no outstanding request.
        _ = await harness.core.receive(#"{"id":"native-1","result":7}"#, isMainFrame: true, origin: nil)
        XCTAssertEqual(harness.kinds, [.unknownResponse])
    }

    @MainActor
    func testAResponseInjectedBeforeTheTimeoutSettlementEndsTheCallWithTimeout() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .silent }
        try await harness.connect()
        // The test clock is frozen, so the call's deadline does not end on the
        // wall clock: it ends only when the test advances the clock past it.
        harness.testClock.freeze()
        let call = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .milliseconds(50))
        }
        // Observed explicitly: the call is outstanding before its deadline ends.
        await waitForOutstanding(harness, 1)
        // Advancing the clock ends the deadline and schedules the timeout's
        // settlement job, which can only run after the turn. The response is
        // injected in the same turn, while the call is still outstanding and
        // already expired: the core rechecks the deadline before accepting it,
        // so the call ends with -32001, not with the response's result.
        harness.testClock.advance(by: .milliseconds(100))
        _ = await harness.core.receive(#"{"id":"native-1","result":7}"#, isMainFrame: true, origin: nil)
        do {
            let result = try await awaitSettled(call, "the expired call")
            XCTFail("The call should have timed out, but it settled with \(result)")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.timeout)
        }
    }

    // MARK: - Cancellation

    @MainActor
    func testACancelledCallEndsWithCancelledAndADelayedResponseIsDropped() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .silent }
        try await harness.connect()
        // No timeout: only cancellation can end the call. The task is
        // cancelled before its body runs, so the page must never receive the
        // request. The await is bounded with the shared `awaitSettled`: if
        // cancellation stops resuming the call, the bound fails the test within
        // the test deadline instead of stalling CI.
        let call = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .zero)
        }
        call.cancel()
        do {
            _ = try await awaitSettled(call, "the cancelled call")
            XCTFail("The call should have been cancelled")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.cancelled)
        }
        // The request was never sent: only the hello result was delivered.
        XCTAssertEqual(harness.transport.delivered.count, 1)
        // The delayed response matches no outstanding request.
        _ = await harness.core.receive(#"{"id":"native-1","result":7}"#, isMainFrame: true, origin: nil)
        XCTAssertEqual(harness.kinds, [.unknownResponse])
    }

    @MainActor
    func testACancelledQueuedCallIsSettledWithoutBeingSentWhenHelloWinsTheRace() async throws {
        let harness = Harness()
        // No timeout: only cancellation can end the call. It is made before
        // the handshake, so it waits in the queue.
        let call = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .zero)
        }
        // Observed explicitly: the call is registered in the queue — so that,
        // when the hello is delivered, only the flush can settle it, not the
        // pre-registration cancellation guard — and the handshake is not
        // complete, so the request was not sent.
        await waitForQueued(harness, 1)
        XCTAssertEqual(harness.transport.delivered.count, 0)
        // The answer to the ping flushes the queue in the turn it arrives in:
        // cancelling right before it sets the signal before the flush,
        // without yielding to the settlement job, which can only run after
        // the turn.
        harness.beforePingAnswer = { [call] in
            call.cancel()
        }
        try await harness.connect()
        // The flush settled the cancelled call; the await is bounded.
        do {
            _ = try await awaitSettled(call, "the cancelled queued call")
            XCTFail("The call should have been cancelled")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.cancelled)
        }
        // The page received the hello result, but never the request.
        XCTAssertEqual(harness.transport.callIds, [nil])
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testAResponseInjectedBeforeTheCancellationSettlementEndsTheCallWithCancelled() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .silent }
        try await harness.connect()
        // No timeout: only cancellation can end the call. It is made after the
        // handshake, so it is sent and becomes outstanding.
        let call = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .zero)
        }
        // Observed explicitly: the call is outstanding before it is cancelled.
        await waitForOutstanding(harness, 1)
        // Cancelling sets the signal synchronously; the settlement job it
        // schedules can only run after the turn. The response is injected in the
        // same turn, while the call is still outstanding and already cancelled:
        // the core rechecks the signal before accepting it, so the call ends with
        // -32002, not with the response's result.
        call.cancel()
        _ = await harness.core.receive(#"{"id":"native-1","result":7}"#, isMainFrame: true, origin: nil)
        do {
            let result = try await awaitSettled(call, "the cancelled call")
            XCTFail("The call should have been cancelled, but it settled with \(result)")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.cancelled)
        }
    }

    // MARK: - Page reset

    @MainActor
    func testAPageResetRejectsTheCallsAndDropsTheEvents() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .silent }
        try await harness.connect()
        // Page one: an outstanding call the page never answers. The tasks are
        // cancelled on cleanup: their timeouts are disabled, so a regression
        // that never settles them must not hang the CI job.
        let first = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .zero)
        }
        defer { first.cancel() }
        // Observed explicitly: the call registered while page one is
        // connected, so the reset below settles it from the outstanding
        // state instead of racing its registration.
        await waitForOutstanding(harness, 1)
        // Page two begins: the old call is rejected with Not connected.
        harness.core.startPage(token: nil)
        do {
            _ = try await awaitSettled(first, "page one's call")
            XCTFail("The old call should have been rejected")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.notConnected)
        }
        // Page two: a new call queues, and an event queues behind it.
        let second = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .zero)
        }
        defer { second.cancel() }
        // Observed explicitly: the call registered on page two before the
        // reset settles it from the queue.
        await waitForQueued(harness, 1)
        try harness.core.emit("page.changed", data: nil)
        // Page three begins: the queued call is rejected, the queued event is dropped.
        harness.core.startPage(token: nil)
        do {
            _ = try await awaitSettled(second, "page two's queued call")
            XCTFail("The queued call should have been rejected")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.notConnected)
        }
        XCTAssertEqual(harness.kinds, [.eventDropped])
        // The new page needs a new handshake, and its request IDs start over.
        try await harness.connect()
        harness.pageMethods["math.add"] = { _ in .result(0) }
        let result = try await callMathAdd(harness)
        XCTAssertEqual(result, 0)
        XCTAssertEqual(stringMember(delivered(harness, harness.transport.delivered.count - 1), "id"), "native-1")
    }

    // MARK: - Pages restored from the back/forward cache

    @MainActor
    func testARestoredPageGetsItsOwnHandshakeStateBack() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .result(0) }
        // Page A connects and makes two calls: native-1 and native-2.
        harness.core.startPage(token: "a")
        try await harness.connect()
        _ = try await callMathAdd(harness)
        _ = try await callMathAdd(harness)
        // Page B starts and never sends a hello: its handshake is not complete.
        harness.core.startPage(token: "b")
        XCTAssertFalse(harness.core.isHandshakeComplete)
        // A comes back from the back/forward cache, without a new hello: its
        // handshake is complete with its fixed version (spec §13.4).
        XCTAssertTrue(harness.core.restorePage(token: "a"))
        XCTAssertTrue(harness.core.isHandshakeComplete)
        XCTAssertEqual(harness.core.pageVersion, 1)
        // A's calls are sent at once, and its request IDs continue: an ID is
        // never reused within a page (spec §7).
        let delivered = harness.transport.delivered.count
        _ = try await callMathAdd(harness)
        XCTAssertEqual(stringMember(self.delivered(harness, delivered), "id"), "native-3")
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testLeavingAPageForARestoredOneSettlesWhatItLeft() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .silent }
        harness.core.startPage(token: "a")
        try await harness.connect()
        harness.core.startPage(token: "b")
        try await harness.connect()
        // Page B has an outstanding call when A is restored. The task is
        // cancelled on cleanup: its timeout is disabled, so a regression that
        // never settles it must not hang the CI job.
        let call = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .zero)
        }
        defer { call.cancel() }
        await waitForOutstanding(harness, 1)
        harness.core.restorePage(token: "a")
        do {
            _ = try await awaitSettled(call, "page B's call")
            XCTFail("Page B's call should have been rejected")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.notConnected)
        }
        XCTAssertEqual(harness.core.outstandingCallCount, 0)
        // B is kept in turn, and comes back connected too.
        XCTAssertTrue(harness.core.restorePage(token: "b"))
        XCTAssertTrue(harness.core.isHandshakeComplete)
    }

    @MainActor
    func testAPageRestoredBeforeItConnectedStillNeedsItsHandshake() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .result(0) }
        harness.core.startPage(token: "a")
        harness.core.startPage(token: "b")
        try await harness.connect()
        XCTAssertTrue(harness.core.restorePage(token: "a"))
        XCTAssertFalse(harness.core.isHandshakeComplete)
        try await harness.connect()
        XCTAssertEqual(harness.core.pageVersion, 1)
    }

    @MainActor
    func testRestoringAnUnknownPageStartsANewOne() async throws {
        let harness = Harness()
        harness.core.startPage(token: "a")
        try await harness.connect()
        XCTAssertFalse(harness.core.restorePage(token: "unknown"))
        XCTAssertFalse(harness.core.isHandshakeComplete)
        // A restore of the current page changes nothing.
        try await harness.connect()
        XCTAssertTrue(harness.core.restorePage(token: "unknown"))
        XCTAssertTrue(harness.core.isHandshakeComplete)
        // A page is restored once: its saved state is used up.
        harness.core.startPage(token: "b")
        XCTAssertTrue(harness.core.restorePage(token: "a"))
        harness.core.startPage(token: "c")
        XCTAssertTrue(harness.core.restorePage(token: "a"))
        XCTAssertTrue(harness.core.isHandshakeComplete)
    }

    @MainActor
    func testAnAdoptedPageIsKeptWithoutAReset() async throws {
        let harness = Harness()
        // The page loaded before the bridge attached connects, then gets its
        // token: its handshake stays complete.
        try await harness.connect()
        harness.core.adoptPage(token: "loaded")
        XCTAssertTrue(harness.core.isHandshakeComplete)
        // A page that has a token keeps it.
        harness.core.adoptPage(token: "other")
        harness.core.startPage(token: "b")
        XCTAssertFalse(harness.core.restorePage(token: "other"))
        harness.core.startPage(token: "c")
        XCTAssertTrue(harness.core.restorePage(token: "loaded"))
        XCTAssertTrue(harness.core.isHandshakeComplete)
    }

    @MainActor
    func testTheSavedPagesAreBounded() async throws {
        let harness = Harness()
        let limit = BridgeCore.savedPageLimit
        for index in 0...limit {
            harness.core.startPage(token: "page-\(index)")
        }
        harness.core.startPage(token: "last")
        XCTAssertEqual(harness.core.savedPageCount, limit)
        // The oldest page is dropped first; the newer ones are kept.
        XCTAssertTrue(harness.core.restorePage(token: "page-\(limit)"))
        XCTAssertTrue(harness.core.restorePage(token: "page-1"))
        XCTAssertFalse(harness.core.restorePage(token: "page-0"))
    }

    // MARK: - Request IDs

    @MainActor
    func testALateDeliveryFromAPreviousPageDoesNotSettleTheNewPage() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .silent }
        try await harness.connect()
        // Page one: a call whose delivery completion is held until later.
        harness.transport.holdsNext = true
        // Page one's call: it is rejected with -32004 when the page goes away.
        // The task is cancelled on cleanup: its timeout is disabled, so a
        // regression that never settles it must not hang the CI job.
        let first = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .zero)
        }
        defer { first.cancel() }
        // Observed explicitly: page one's call is outstanding, so its request
        // was sent and captured the held completion before the reset below.
        await waitForOutstanding(harness, 1)
        // Page two starts before page one's delivery finishes.
        harness.core.startPage(token: nil)
        try await harness.connect()
        // Page two's first call reuses the request ID, and the page never
        // answers: it is outstanding while page one's delivery is in flight.
        let second = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .zero)
        }
        // Observed explicitly: page two's call is outstanding before the
        // late failure below, so the injected answer matches it instead of
        // being dropped as unknown.
        await waitForOutstanding(harness, 1)
        // Page one's delivery now fails, late.
        harness.transport.releaseHeld(succeeded: false)
        // The failure is reported, but it settles nothing on page two:
        XCTAssertEqual(harness.kinds, [.deliveryError])
        // Page two's call still receives the page's answer; the await is bounded.
        _ = await harness.core.receive(#"{"id":"native-1","result":9}"#, isMainFrame: true, origin: nil)
        let result = try await awaitSettled(second, "page two's call")
        XCTAssertEqual(result, 9)
    }

    @MainActor
    func testMessagesMadeByADiagnosticCallbackDuringAPageResetJoinTheNewPage() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .result(0) }
        // The page's handshake never completes, so that its queued event is
        // reported when the page goes away.
        try harness.core.emit("page.changed", data: nil)
        // The diagnostic callback makes an event and a call while the old
        // page's queued event is reported as dropped.
        harness.onDiagnosticItem = { [weak harness] diagnostic in
            guard diagnostic.kind == .eventDropped else { return }
            try? harness?.core.emit("page.followup", data: nil)
            Task { @MainActor in
                _ = try? await harness?.core.call("math.add", params: nil, timeout: .seconds(5))
            }
        }
        harness.core.startPage(token: nil)
        // The follow-up messages belong to the new page: they wait in its
        // queue and are sent, in order, right after the hello result, instead
        // of being discarded with the old state (or, for the call, never
        // settling). Observed explicitly before the handshake: a bare
        // `Task.yield()` does not guarantee that the callback's call has
        // registered, and the test would also pass when the call registers
        // after hello and is sent immediately, bypassing the queue it covers.
        await waitForQueued(harness, 2)
        try await harness.connect()
        XCTAssertEqual(harness.kinds, [.eventDropped])
        XCTAssertEqual(harness.transport.delivered.count, 3)
        XCTAssertEqual(delivered(harness, 0), ["id": "js-1", "result": ["version": 1]])
        XCTAssertEqual(delivered(harness, 1), ["event": "page.followup"])
        XCTAssertEqual(delivered(harness, 2), ["id": "native-1", "method": "math.add"])
    }

    // MARK: - A missing receive function

    @MainActor
    func testReadyDoesNotFailWhenTheReceiveFunctionIsMissing() async throws {
        let harness = Harness()
        try await harness.connect()
        // The page loses its receive function.
        harness.transport.missingReceiver = true
        // A ready to such a page is a no-op, not a delivery failure: the
        // page's own hello completes the handshake (spec §13.3).
        harness.core.sendReady()
        XCTAssertEqual(harness.kinds, [])
        // The ready was sent with `failOnMissingReceiver` false; the hello
        // result, which goes back as the reply when it cannot be delivered,
        // with it true.
        XCTAssertEqual(harness.transport.failOnMissingReceivers, [true, false])
    }

    @MainActor
    func testACallToAPageWithoutAReceiveFunctionFailsWithNotConnected() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .silent }
        try await harness.connect()
        harness.transport.missingReceiver = true
        do {
            _ = try await callMathAdd(harness)
            XCTFail("The call should have failed with Not connected")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.notConnected)
        }
        XCTAssertEqual(harness.kinds, [.deliveryError])
    }

    @MainActor
    func testRequestIDsCountUpPerPage() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .result(0) }
        try await harness.connect()
        _ = try await callMathAdd(harness)
        _ = try await callMathAdd(harness)
        // The hello result, then the two requests.
        XCTAssertEqual(harness.transport.callIds, [nil, "native-1", "native-2"])
        // A new page starts the count over.
        harness.core.startPage(token: nil)
        try await harness.connect()
        _ = try await callMathAdd(harness)
        // The hello result is a delivered message too: the request is last.
        XCTAssertEqual(stringMember(delivered(harness, 4), "id"), "native-1")
        XCTAssertEqual(harness.transport.callIds[4], "native-1")
    }

    // MARK: - Failed delivery

    @MainActor
    func testAFailedDeliveryReportsAndSettlesWithNotConnected() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .silent }
        try await harness.connect()
        harness.transport.failsNext = true
        do {
            _ = try await callMathAdd(harness)
            XCTFail("The call should have failed")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.notConnected)
        }
        XCTAssertEqual(harness.kinds, [.deliveryError])
        XCTAssertTrue(harness.diagnostics.first?.error is DeliveryFailure)
        // The page never received the request, so a delayed response is dropped.
        _ = await harness.core.receive(#"{"id":"native-1","result":7}"#, isMainFrame: true, origin: nil)
        XCTAssertEqual(harness.kinds, [.deliveryError, .unknownResponse])
    }

    // MARK: - Size limit

    @MainActor
    func testAnOversizedRequestIsRefusedWithoutBeingQueued() async throws {
        let harness = Harness(maxMessageSize: 1_048_576)
        try await harness.connect()
        let big: JSONValue = ["pad": .string(String(repeating: "x", count: 1_048_576))]
        do {
            _ = try await callMathAdd(harness, params: big)
            XCTFail("The call should have been refused")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.messageTooLarge)
        }
        // Only the hello result was ever delivered.
        XCTAssertEqual(harness.transport.delivered.count, 1)
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testAnOversizedEventReportsAndIsRefused() async throws {
        let harness = Harness(maxMessageSize: 1_048_576)
        try await harness.connect()
        let big: JSONValue = ["pad": .string(String(repeating: "x", count: 1_048_576))]
        XCTAssertThrowsError(try harness.core.emit("page.changed", data: big)) { error in
            XCTAssertEqual((error as? BridgeError)?.code, ErrorCode.messageTooLarge)
        }
        XCTAssertEqual(harness.kinds, [.eventTooLarge])
        // The event was not queued and was never delivered.
        XCTAssertEqual(harness.transport.delivered.count, 1)
    }

    // MARK: - Depth limit

    /// A JSON array nested `levels` levels deep around `1`.
    private func nestedArrays(_ levels: Int) -> JSONValue {
        var value: JSONValue = .number("1")
        for _ in 0..<levels { value = .array([value]) }
        return value
    }

    @MainActor
    func testADeepRequestIsRefusedWithoutBeingQueued() async throws {
        let harness = Harness()
        try await harness.connect()
        // The request object and its params add two levels: 511 nested arrays
        // make the request text 513 levels deep (spec §10.1).
        do {
            _ = try await callMathAdd(harness, params: ["n": nestedArrays(JSONParser.maxDepth - 1)])
            XCTFail("The call should have been refused")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.messageTooLarge)
        }
        // Only the hello result was ever delivered.
        XCTAssertEqual(harness.transport.delivered.count, 1)
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testARequestAtTheDepthLimitIsSent() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .result(["sum": 7]) }
        try await harness.connect()
        // 510 nested arrays: the request object and its params bring the text
        // to 512 levels, the limit, so the call is sent and settles.
        let result = try await callMathAdd(harness, params: ["n": nestedArrays(JSONParser.maxDepth - 2)])
        XCTAssertEqual(result, ["sum": 7])
        XCTAssertEqual(harness.transport.delivered.count, 2)
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testADeepEventReportsAndIsRefused() async throws {
        let harness = Harness()
        try await harness.connect()
        // The event object adds one level: 512 nested arrays make the event
        // text 513 levels deep (spec §10.1).
        XCTAssertThrowsError(try harness.core.emit("page.changed", data: nestedArrays(JSONParser.maxDepth))) { error in
            XCTAssertEqual((error as? BridgeError)?.code, ErrorCode.messageTooLarge)
        }
        XCTAssertEqual(harness.kinds, [.eventTooLarge])
        // The event was not queued and was never delivered.
        XCTAssertEqual(harness.transport.delivered.count, 1)
    }

    @MainActor
    func testAnEventAtTheDepthLimitIsSent() async throws {
        let harness = Harness()
        try await harness.connect()
        // 511 nested arrays: the event object brings the text to 512 levels,
        // the limit, so the event is sent.
        try harness.core.emit("page.changed", data: nestedArrays(JSONParser.maxDepth - 1))
        XCTAssertEqual(harness.kinds, [])
        XCTAssertEqual(harness.transport.delivered.count, 2)
    }

    // MARK: - Responses

    @MainActor
    func testAResponseSettlesTheCallWithItsResultOrError() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .result(["sum": "3 + 4"]) }
        harness.pageMethods["camera.fail"] = { _ in .error(code: 1001, message: "Camera busy", data: ["camera": "front"]) }
        try await harness.connect()
        // The page answers through the simulated transport; the call settles.
        // Each call is made in a task that is cancelled on cleanup and awaited
        // with the shared `awaitSettled`: their timeouts are disabled, so a
        // regression that never settles them must fail the test within the
        // test deadline instead of hanging the CI job.
        let sum = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .zero)
        }
        defer { sum.cancel() }
        let result = try await awaitSettled(sum, "the math.add call")
        XCTAssertEqual(result, ["sum": "3 + 4"])
        let camera = Task { @MainActor in
            try await harness.core.call("camera.fail", params: nil, timeout: .zero)
        }
        defer { camera.cancel() }
        do {
            _ = try await awaitSettled(camera, "the camera.fail call")
            XCTFail("The call should have failed")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, 1001)
            XCTAssertEqual(error.message, "Camera busy")
            XCTAssertEqual(error.data, ["camera": "front"])
        }
        // A second response for the same ID matches no outstanding request.
        _ = await harness.core.receive(#"{"id":"native-1","result":1}"#, isMainFrame: true, origin: nil)
        XCTAssertEqual(harness.kinds, [.unknownResponse])
    }

    @MainActor
    func testAnInvalidResponseIsDroppedUntilAValidOneArrives() async throws {
        let harness = Harness()
        harness.pageMethods["math.add"] = { _ in .silent }
        try await harness.connect()
        let call = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .zero)
        }
        // Observed explicitly: the call is outstanding before the responses
        // below are injected, so its valid answer matches it instead of being
        // dropped; the page stays silent.
        await waitForOutstanding(harness, 1)
        // The response lacks both result and error: dropped, not a crash.
        _ = await harness.core.receive(#"{"id":"native-1"}"#, isMainFrame: true, origin: nil)
        // An invalid error object is dropped, too.
        _ = await harness.core.receive(#"{"id":"native-1","error":{"code":1.5,"message":"x"}}"#, isMainFrame: true, origin: nil)
        XCTAssertEqual(harness.kinds, [.invalidMessage, .invalidMessage])
        // The call is still outstanding: a valid response settles it.
        _ = await harness.core.receive(#"{"id":"native-1","result":1}"#, isMainFrame: true, origin: nil)
        // The await is bounded.
        let result = try await awaitSettled(call, "the call settled by the valid response")
        XCTAssertEqual(result, 1)
    }

    // MARK: - Delivery origin gate (spec §12.1)

    private static let appOrigin = WebOrigin(parsing: "https://app.example")!
    private static let evilOrigin = WebOrigin(parsing: "https://evil.example")!

    @MainActor
    func testDeliveryIsRefusedWhenNoAllowlistIsSet() async throws {
        let harness = Harness(delivery: nil)
        harness.pageMethods["math.add"] = { _ in .result(3) }
        // The page's origin is known and still refused: the default is closed.
        harness.core.startPage(token: "p", origin: Self.appOrigin)
        try await harness.connect()
        // The hello result is not an application-level message: delivered.
        XCTAssertEqual(harness.transport.delivered.count, 1)
        // The event is dropped, never delivered, and reported.
        try harness.core.emit("page.changed", data: nil)
        XCTAssertEqual(harness.transport.delivered.count, 1)
        XCTAssertEqual(harness.kinds, [.deliveryOriginNotAllowed])
        // The call fails with -32004, and the request is never delivered.
        do {
            _ = try await callMathAdd(harness)
            XCTFail("The call should have been refused")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.notConnected)
        }
        XCTAssertEqual(harness.transport.delivered.count, 1)
        XCTAssertEqual(harness.kinds, [.deliveryOriginNotAllowed, .deliveryOriginNotAllowed])
    }

    @MainActor
    func testAnAllowedOriginReceivesDelivery() async throws {
        let harness = Harness(delivery: .origins(["https://app.example"]))
        harness.pageMethods["math.add"] = { _ in .result(3) }
        harness.core.startPage(token: "p", origin: Self.appOrigin)
        try await harness.connect()
        try harness.core.emit("page.changed", data: nil)
        XCTAssertEqual(delivered(harness, 1), ["event": "page.changed"])
        let result = try await callMathAdd(harness)
        XCTAssertEqual(result, 3)
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testAnyOriginIncludesOpaqueOrigins() async throws {
        // No page start: the page's origin is not known (opaque).
        let harness = Harness(delivery: .anyOrigin)
        try await harness.connect()
        try harness.core.emit("page.changed", data: nil)
        XCTAssertEqual(delivered(harness, 1), ["event": "page.changed"])
        XCTAssertEqual(harness.kinds, [])
        // An opaque origin matches no entry of `.origins`.
        let strict = Harness(delivery: .origins(["https://app.example"]))
        try await strict.connect()
        try strict.core.emit("page.changed", data: nil)
        XCTAssertEqual(strict.transport.delivered.count, 1)
        XCTAssertEqual(strict.kinds, [.deliveryOriginNotAllowed])
    }

    @MainActor
    func testQueuedMessagesAreCheckedWhenTheQueueFlushes() async throws {
        let harness = Harness(delivery: .origins(["https://app.example"]))
        harness.pageMethods["math.add"] = { _ in .result(3) }
        // A page whose origin is not allowed: the messages made before its
        // handshake wait in the queue.
        harness.core.startPage(token: "p", origin: Self.evilOrigin)
        try harness.core.emit("page.changed", data: nil)
        let call = Task { @MainActor in
            try await harness.core.call("math.add", params: nil, timeout: .zero)
        }
        defer { call.cancel() }
        await waitForQueued(harness, 2)
        try await harness.connect()
        // The hello result went out; the queued event and call did not.
        XCTAssertEqual(harness.transport.delivered.count, 1)
        do {
            _ = try await awaitSettled(call, "the queued call")
            XCTFail("The queued call should have been refused")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.notConnected)
        }
        // In the queue's order: the event first, then the call.
        XCTAssertEqual(harness.kinds, [.deliveryOriginNotAllowed, .deliveryOriginNotAllowed])
    }

    @MainActor
    func testTheHandshakeIsNotGated() async throws {
        let harness = Harness(delivery: nil)
        // The hello result is delivered with no allowlist set: the handshake
        // is not subject to the delivery allowlist (spec §12.1).
        let reply = try await harness.connect()
        XCTAssertNil(reply)
        XCTAssertEqual(delivered(harness, 0), ["id": "js-1", "result": ["version": 1]])
        harness.core.sendReady()
        XCTAssertEqual(harness.transport.delivered.count, 2)
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testTheDeliveryAllowlistAppliesToTheNextMessageSent() async throws {
        let harness = Harness(delivery: nil)
        harness.pageMethods["math.add"] = { _ in .result(3) }
        harness.core.startPage(token: "p", origin: Self.appOrigin)
        try await harness.connect()
        // Closed: refused.
        try harness.core.emit("page.changed", data: nil)
        XCTAssertEqual(harness.transport.delivered.count, 1)
        // An invalid entry throws and changes nothing.
        XCTAssertThrowsError(try harness.core.setDeliveryAllowedOrigins(.origins(["not an origin"])))
        try harness.core.emit("page.changed", data: nil)
        XCTAssertEqual(harness.transport.delivered.count, 1)
        // Setting an allowlist that holds the page's origin delivers.
        try harness.core.setDeliveryAllowedOrigins(.origins(["https://app.example"]))
        try harness.core.emit("page.changed", data: nil)
        XCTAssertEqual(delivered(harness, 1), ["event": "page.changed"])
        // Removing it closes delivery again; only the first removal reports
        // that there was an allowlist.
        XCTAssertTrue(harness.core.removeDeliveryAllowedOrigins())
        XCTAssertFalse(harness.core.removeDeliveryAllowedOrigins())
        try harness.core.emit("page.changed", data: nil)
        XCTAssertEqual(harness.transport.delivered.count, 2)
    }

    @MainActor
    func testAPageIsCheckedAgainstTheOriginRecordedForIt() async throws {
        let harness = Harness(delivery: .origins(["https://app.example"]))
        harness.pageMethods["math.add"] = { _ in .result(3) }
        // Page A, from the allowed origin: it receives.
        harness.core.startPage(token: "a", origin: Self.appOrigin)
        try await harness.connect()
        try harness.core.emit("page.a", data: nil)
        XCTAssertEqual(delivered(harness, 1), ["event": "page.a"])
        // Page B starts from another origin, then A is restored from the
        // back/forward cache: delivery follows the current page's own origin.
        harness.core.startPage(token: "b", origin: Self.evilOrigin)
        XCTAssertTrue(harness.core.restorePage(token: "a", origin: Self.appOrigin))
        try harness.core.emit("page.back", data: nil)
        XCTAssertEqual(delivered(harness, 2), ["event": "page.back"])
        // A page adopted when the bridge attached is checked against its own
        // origin, too.
        let adopted = Harness(delivery: .origins(["https://app.example"]))
        adopted.core.adoptPage(token: "loaded", origin: Self.appOrigin)
        try await adopted.connect()
        try adopted.core.emit("page.changed", data: nil)
        XCTAssertEqual(delivered(adopted, 1), ["event": "page.changed"])
        XCTAssertEqual(adopted.kinds, [])
    }
}
