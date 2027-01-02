import Foundation
import WebKit
import XCTest
@testable import SlimBridge

/// The typed `register` overloads of `Bridge`: params decoding, result
/// encoding, and error mapping. Driven through the core, without a web view.
final class BridgeTests: XCTestCase {
    struct AddParams: Decodable, Sendable {
        var a: Int
        var b: Int
    }

    struct Info: Encodable, Sendable {
        var name: String
        var path: String
    }

    @MainActor
    private final class KindLog {
        var kinds: [Diagnostic.Kind] = []
    }

    /// The origin of the test page; every module the tests use allows it.
    private static let origin = WebOrigin(parsing: "https://example.com")

    @MainActor
    private func allowTestModules(_ bridge: Bridge) throws {
        for module in ["app", "device", "echo", "image", "map", "math", "wrap"] {
            try bridge.setAllowedOrigins(.origins(["https://example.com"]), forModule: module)
        }
    }

    @MainActor
    private func connectedBridge() async throws -> Bridge {
        let bridge = Bridge()
        try allowTestModules(bridge)
        // Delivery is closed by default (spec §12.1), and these tests drive
        // it without a web view, so no page origin is recorded: allow any.
        try bridge.setDeliveryAllowedOrigins(.anyOrigin)
        let reply = await bridge.core.receive(#"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#, isMainFrame: true, origin: Self.origin)
        XCTAssertEqual(reply, #"{"id":"js-0","result":{"version":1}}"#)
        // There is no page to answer the ping of the connection check, but
        // an event from the page confirms it too (spec §13.4).
        _ = await bridge.core.receive(#"{"event":"page.opened"}"#, isMainFrame: true, origin: Self.origin)
        return bridge
    }

    @MainActor
    private func call(_ bridge: Bridge, _ text: String) async throws -> JSONValue? {
        guard let reply = await bridge.core.receive(text, isMainFrame: true, origin: Self.origin) else { return nil }
        return try JSONParser.parse(reply)
    }

    @MainActor
    func testDecodesParamsAndEncodesTheResult() async throws {
        let bridge = try await connectedBridge()
        try bridge.register("math.add") { (p: AddParams) async throws -> Int in p.a + p.b }
        let reply = try await call(bridge, #"{"id":"js-1","method":"math.add","params":{"a":1,"b":2}}"#)
        XCTAssertEqual(reply, ["id": "js-1", "result": 3])
    }

    @MainActor
    func testEncodesStructsWithoutEscapingSlashes() async throws {
        let bridge = try await connectedBridge()
        try bridge.register("device.getInfo") { () async throws -> Info in Info(name: "x", path: "a/b") }
        let reply = await bridge.core.receive(#"{"id":"js-1","method":"device.getInfo","params":{"ignored":1}}"#, isMainFrame: true, origin: Self.origin)
        XCTAssertEqual(reply.map { $0.contains(#"a\/b"#) }, false)
        XCTAssertEqual(try reply.map { try JSONParser.parse($0) }, ["id": "js-1", "result": ["name": "x", "path": "a/b"]])
    }

    @MainActor
    func testVoidHandlersAnswerNull() async throws {
        let bridge = try await connectedBridge()
        try bridge.register("app.ping") { () async throws -> Void in }
        try bridge.register("app.log") { (_: JSONValue) async throws -> Void in }
        let ping = try await call(bridge, #"{"id":"js-1","method":"app.ping"}"#)
        XCTAssertEqual(ping, ["id": "js-1", "result": .null])
        let log = try await call(bridge, #"{"id":"js-2","method":"app.log","params":{"text":"x"}}"#)
        XCTAssertEqual(log, ["id": "js-2", "result": .null])
    }

    @MainActor
    func testAbsentParamsDecodeLikeAnEmptyObject() async throws {
        struct StatusParams: Decodable, Sendable { var verbose: Bool? }
        let bridge = try await connectedBridge()
        try bridge.register("app.status") { (p: StatusParams) async throws -> Bool in p.verbose ?? false }
        let reply = try await call(bridge, #"{"id":"js-1","method":"app.status"}"#)
        XCTAssertEqual(reply, ["id": "js-1", "result": false])
    }

    @MainActor
    func testParamsThatDoNotDecodeAreInvalidParams() async throws {
        let bridge = try await connectedBridge()
        try bridge.register("math.add") { (p: AddParams) async throws -> Int in p.a + p.b }
        let missing = try await call(bridge, #"{"id":"js-1","method":"math.add","params":{"a":1}}"#)
        XCTAssertEqual(missing, ["id": "js-1", "error": ["code": -32602, "message": "Invalid params", "data": ["path": "b"]]])
        let wrongType = try await call(bridge, #"{"id":"js-2","method":"math.add","params":{"a":1,"b":"2"}}"#)
        XCTAssertEqual(wrongType, ["id": "js-2", "error": ["code": -32602, "message": "Invalid params", "data": ["path": "b"]]])
    }

    @MainActor
    func testJSONValueParamsKeepNumbers() async throws {
        let bridge = try await connectedBridge()
        try bridge.register("echo.value") { (p: JSONValue) async throws -> JSONValue in p }
        let reply = try await call(bridge, #"{"id":"js-1","method":"echo.value","params":{"n":42,"s":"x","a":[true,null]}}"#)
        XCTAssertEqual(reply, ["id": "js-1", "result": ["n": 42, "s": "x", "a": [true, .null]]])
    }

    @MainActor
    func testJSONValueParamsAndResultsKeepNumberText() async throws {
        let bridge = try await connectedBridge()
        try bridge.register("echo.value") { (p: JSONValue) async throws -> JSONValue in p }
        let text = #"{"id":"js-1","method":"echo.value","params":{"big":18446744073709551617,"exp":1E+2,"pad":0.80}}"#
        let reply = await bridge.core.receive(text, isMainFrame: true, origin: Self.origin)
        XCTAssertEqual(reply, #"{"id":"js-1","result":{"big":18446744073709551617,"exp":1E+2,"pad":0.80}}"#)
    }

    @MainActor
    func testJSONValueEchoesAValueNestedAtTheLimit() async throws {
        // Spec §10: a request nested 512 levels deep (the request, params,
        // and 510 arrays) is answered, and so is its echo. The handler's
        // result is checked and written off the main actor, on a thread with
        // a small stack, so neither may take one call per level.
        let bridge = try await connectedBridge()
        try bridge.register("echo.value") { (p: JSONValue) async throws -> JSONValue in p }
        let depth = JSONParser.maxDepth - 2
        let nested = String(repeating: "[", count: depth) + "1" + String(repeating: "]", count: depth)
        let text = #"{"id":"js-1","method":"echo.value","params":{"n":"# + nested + "}}"
        let reply = await bridge.core.receive(text, isMainFrame: true, origin: Self.origin)
        XCTAssertEqual(reply, #"{"id":"js-1","result":{"n":"# + nested + "}}")
    }

    @MainActor
    func testATypedHandlerDecodesParamsNestedAtTheLimit() async throws {
        // A typed handler checks its params for member-name collisions
        // (`firstNameCollisionPath`) off the main actor, on a thread with a
        // small stack, so the check may not take one call per level: params
        // nested at the limit (spec §10) must be answered, not crash the host.
        let bridge = try await connectedBridge()
        try bridge.register("math.add") { (p: AddParams) async throws -> Int in p.a + p.b }
        let depth = JSONParser.maxDepth - 2
        let nested = String(repeating: "[", count: depth) + "1" + String(repeating: "]", count: depth)
        let text = #"{"id":"js-1","method":"math.add","params":{"a":1,"b":2,"x":"# + nested + "}}"
        let reply = await bridge.core.receive(text, isMainFrame: true, origin: Self.origin)
        XCTAssertEqual(reply, #"{"id":"js-1","result":3}"#)
    }

    @MainActor
    func testMemberNamesWithLoneSurrogatesStayDistinct() async throws {
        // `JSON.stringify` writes these two distinct JavaScript names as
        // `"\ud800"` and `"\ufffd"`: the handler gets both members, and the
        // lone surrogate goes back to the page as an escape.
        let bridge = try await connectedBridge()
        try bridge.register("echo.value") { (p: JSONValue) async throws -> JSONValue in p }
        let echo = await bridge.core.receive(#"{"id":"js-1","method":"echo.value","params":{"\ud800":1,"\ufffd":2}}"#, isMainFrame: true, origin: Self.origin)
        XCTAssertEqual(echo, "{\"id\":\"js-1\",\"result\":{\"\\ud800\":1,\"\u{FFFD}\":2}}")

        // A typed handler still decodes params that have such a name.
        try bridge.register("math.add") { (p: AddParams) async throws -> Int in p.a + p.b }
        let sum = try await call(bridge, #"{"id":"js-2","method":"math.add","params":{"a":1,"b":2,"\udc00":3}}"#)
        XCTAssertEqual(sum, ["id": "js-2", "result": 3])
    }

    @MainActor
    private final class CallCount {
        var count = 0
    }

    @MainActor
    func testNamesThatMergeAsSwiftStringsAreInvalidParamsForTypedHandlers() async throws {
        // `JSONDecoder` would see each pair as one member and drop a value.
        let bridge = try await connectedBridge()
        let calls = CallCount()
        try bridge.register("map.sum") { (p: [String: Int]) async throws -> Int in
            await MainActor.run { calls.count += 1 }
            return p.values.reduce(0, +)
        }
        let surrogate = try await call(bridge, #"{"id":"js-1","method":"map.sum","params":{"\ud800":1,"\ufffd":2}}"#)
        XCTAssertEqual(surrogate, ["id": "js-1", "error": ["code": -32602, "message": "Invalid params", "data": ["path": "\u{FFFD}"]]])
        let canonical = try await call(bridge, #"{"id":"js-2","method":"map.sum","params":{"x":{"\u00e9":1,"e\u0301":2}}}"#)
        XCTAssertEqual(canonical, ["id": "js-2", "error": ["code": -32602, "message": "Invalid params", "data": ["path": "x.\u{E9}"]]])
        XCTAssertEqual(calls.count, 0)

        // A `JSONValue` handler still gets both members.
        try bridge.register("echo.value") { (p: JSONValue) async throws -> JSONValue in p }
        let echo = await bridge.core.receive(#"{"id":"js-3","method":"echo.value","params":{"\ud800":1,"\ufffd":2}}"#, isMainFrame: true, origin: Self.origin)
        XCTAssertEqual(echo, "{\"id\":\"js-3\",\"result\":{\"\\ud800\":1,\"\u{FFFD}\":2}}")
    }

    @MainActor
    func testAJSONValueResultWithAnInvalidNumberIsAnInternalError() async throws {
        let log = KindLog()
        let bridge = Bridge(options: .init(onDiagnostic: { log.kinds.append($0.kind) }))
        try allowTestModules(bridge)
        _ = await bridge.core.receive(#"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#, isMainFrame: true, origin: Self.origin)
        try bridge.register("math.bad") { () async throws -> JSONValue in ["n": .number("NaN")] }
        let reply = try await call(bridge, #"{"id":"js-1","method":"math.bad"}"#)
        XCTAssertEqual(reply, ["id": "js-1", "error": ["code": -32603, "message": "Internal error"]])
        XCTAssertEqual(log.kinds, [.handlerError])
    }

    @MainActor
    func testABridgeErrorWithAnInvalidNumberInDataIsAnInternalError() async throws {
        let log = KindLog()
        let bridge = Bridge(options: .init(onDiagnostic: { log.kinds.append($0.kind) }))
        try allowTestModules(bridge)
        _ = await bridge.core.receive(#"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#, isMainFrame: true, origin: Self.origin)
        try bridge.register("math.fail") { () async throws -> JSONValue in
            throw BridgeError(code: 7, message: "Failed", data: ["detail": [.number("NaN")]])
        }
        let reply = try await call(bridge, #"{"id":"js-1","method":"math.fail"}"#)
        XCTAssertEqual(reply, ["id": "js-1", "error": ["code": -32603, "message": "Internal error"]])
        XCTAssertEqual(log.kinds, [.handlerError])
    }

    @MainActor
    func testAnUnencodableResultIsAnInternalError() async throws {
        let log = KindLog()
        let bridge = Bridge(options: .init(onDiagnostic: { log.kinds.append($0.kind) }))
        try allowTestModules(bridge)
        _ = await bridge.core.receive(#"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#, isMainFrame: true, origin: Self.origin)
        try bridge.register("math.nan") { () async throws -> Double in .nan }
        let reply = try await call(bridge, #"{"id":"js-1","method":"math.nan"}"#)
        XCTAssertEqual(reply, ["id": "js-1", "error": ["code": -32603, "message": "Internal error"]])
        XCTAssertEqual(log.kinds, [.handlerError])
    }

    struct Wrapped: Encodable, Sendable {
        var value: JSONValue
    }

    @MainActor
    func testNestedJSONValueNamesThatMergeAsSwiftStringsAreAnInternalError() async throws {
        // `JSONEncoder` keys members by `String`, so it would keep only one
        // member of each pair: answer with an error instead of losing one.
        let log = KindLog()
        let bridge = Bridge(options: .init(onDiagnostic: { log.kinds.append($0.kind) }))
        try allowTestModules(bridge)
        _ = await bridge.core.receive(#"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#, isMainFrame: true, origin: Self.origin)
        try bridge.register("wrap.value") { (p: JSONValue) async throws -> Wrapped in Wrapped(value: p) }
        let canonical = try await call(bridge, #"{"id":"js-1","method":"wrap.value","params":{"é":1,"é":2}}"#)
        XCTAssertEqual(canonical, ["id": "js-1", "error": ["code": -32603, "message": "Internal error"]])
        let surrogate = try await call(bridge, #"{"id":"js-2","method":"wrap.value","params":{"\ud800":1,"�":2}}"#)
        XCTAssertEqual(surrogate, ["id": "js-2", "error": ["code": -32603, "message": "Internal error"]])
        XCTAssertEqual(log.kinds, [.handlerError, .handlerError])

        // Distinct names still encode.
        let plain = try await call(bridge, #"{"id":"js-3","method":"wrap.value","params":{"a":1,"b":2}}"#)
        XCTAssertEqual(plain, ["id": "js-3", "result": ["value": ["a": 1, "b": 2]]])
    }

    @MainActor
    func testNestedJSONValueWithInvalidNumberTextIsAnInternalError() async throws {
        // Swift's number initializers accept `01`, `+1`, and `0x10`, which are
        // not JSON numbers: answer with an error, as a direct result does.
        let log = KindLog()
        let bridge = Bridge(options: .init(onDiagnostic: { log.kinds.append($0.kind) }))
        try allowTestModules(bridge)
        _ = await bridge.core.receive(#"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#, isMainFrame: true, origin: Self.origin)
        try bridge.register("wrap.number") { (p: JSONValue) async throws -> Wrapped in
            guard case .object(let members) = p, case .string(let text)? = members["text"] else { throw BridgeError(code: 1, message: "Expected a string") }
            return Wrapped(value: .number(text))
        }
        for (index, text) in ["01", "+1", "0x10", "1."].enumerated() {
            let id = "js-\(index + 1)"
            let reply = try await call(bridge, #"{"id":"\#(id)","method":"wrap.number","params":{"text":"\#(text)"}}"#)
            XCTAssertEqual(reply, ["id": .string(id), "error": ["code": -32603, "message": "Internal error"]], text)
        }
        XCTAssertEqual(log.kinds, [.handlerError, .handlerError, .handlerError, .handlerError])

        // Valid number text still encodes.
        let plain = try await call(bridge, #"{"id":"js-9","method":"wrap.number","params":{"text":"2.5"}}"#)
        XCTAssertEqual(plain, ["id": "js-9", "result": ["value": 2.5]])
    }

    struct ValidatedParams: Decodable, Sendable {
        struct OutOfRange: Error {}
        var quality: Int

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            quality = try container.decode(Int.self, forKey: .quality)
            switch quality {
            case ..<0: throw OutOfRange()
            case 101...: throw BridgeError(code: 7, message: "Too high")
            default: break
            }
        }

        private enum CodingKeys: String, CodingKey { case quality }
    }

    struct ThrowingResult: Encodable, Sendable {
        func encode(to encoder: any Encoder) throws {
            throw BridgeError(code: 7, message: "Not encodable")
        }
    }

    @MainActor
    func testACustomDecodingErrorIsInvalidParams() async throws {
        let log = KindLog()
        let bridge = Bridge(options: .init(onDiagnostic: { log.kinds.append($0.kind) }))
        try allowTestModules(bridge)
        _ = await bridge.core.receive(#"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#, isMainFrame: true, origin: Self.origin)
        try bridge.register("image.save") { (p: ValidatedParams) async throws -> Int in p.quality }
        let ok = try await call(bridge, #"{"id":"js-1","method":"image.save","params":{"quality":50}}"#)
        XCTAssertEqual(ok, ["id": "js-1", "result": 50])
        let custom = try await call(bridge, #"{"id":"js-2","method":"image.save","params":{"quality":-1}}"#)
        XCTAssertEqual(custom, ["id": "js-2", "error": ["code": -32602, "message": "Invalid params"]])
        let bridgeError = try await call(bridge, #"{"id":"js-3","method":"image.save","params":{"quality":200}}"#)
        XCTAssertEqual(bridgeError, ["id": "js-3", "error": ["code": -32602, "message": "Invalid params"]])
        XCTAssertEqual(log.kinds, [])
    }

    @MainActor
    func testABridgeErrorFromEncodingTheResultIsAnInternalError() async throws {
        let log = KindLog()
        let bridge = Bridge(options: .init(onDiagnostic: { log.kinds.append($0.kind) }))
        try allowTestModules(bridge)
        _ = await bridge.core.receive(#"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#, isMainFrame: true, origin: Self.origin)
        try bridge.register("app.result") { () async throws -> ThrowingResult in ThrowingResult() }
        let reply = try await call(bridge, #"{"id":"js-1","method":"app.result"}"#)
        XCTAssertEqual(reply, ["id": "js-1", "error": ["code": -32603, "message": "Internal error"]])
        XCTAssertEqual(log.kinds, [.handlerError])
    }

    func testProtocolVersions() {
        XCTAssertEqual(Bridge.protocolVersions, [1])
        XCTAssertEqual(Bridge.defaultMaxMessageSize, 1_048_576)
    }

    /// The sources of the bridge's user scripts, however WebKit orders them.
    @MainActor
    private func bridgeScriptSources(_ controller: WKUserContentController) -> [String] {
        controller.userScripts.map(\.source).sorted()
    }

    @MainActor
    func testDetachKeepsTheScriptsRegistered() throws {
        // detach() removes the two named handlers. WebKit has no per-script
        // removal, so the bridge's user scripts stay registered (and inert);
        // a second detach() is a no-op.
        let bridge = Bridge()
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        let controller = configuration.userContentController
        XCTAssertEqual(bridgeScriptSources(controller), [Shim.pageStartSource, Shim.source])
        bridge.detach()
        bridge.detach()
        XCTAssertEqual(bridgeScriptSources(controller), [Shim.pageStartSource, Shim.source])
    }

    @MainActor
    func testAReusedConfigurationDoesNotDuplicateScripts() throws {
        // WebKit refuses a second script message handler with the same name,
        // so two bridges cannot share one controller at once; a configuration
        // is reused only after the first bridge detaches (its handlers are
        // gone, its scripts stay registered). install then skips a script
        // whose source is already registered: each script stays once.
        let configuration = WKWebViewConfiguration()
        let first = Bridge()
        first.attach(to: configuration)
        first.detach()
        let second = Bridge()
        second.attach(to: configuration)
        XCTAssertEqual(bridgeScriptSources(configuration.userContentController), [Shim.pageStartSource, Shim.source])
    }

    @MainActor
    func testABridgeWithoutAShimDoesNotRemoveAnInjectedOne() throws {
        // A reused configuration keeps the shim once injected: a later bridge
        // with injectsShim: false does not remove it.
        let configuration = WKWebViewConfiguration()
        let first = Bridge()
        first.attach(to: configuration)
        first.detach()
        let second = Bridge(options: .init(injectsShim: false))
        second.attach(to: configuration)
        XCTAssertEqual(bridgeScriptSources(configuration.userContentController), [Shim.pageStartSource, Shim.source])
    }

    @MainActor
    func testAMessageWithoutAWebViewIsRefusedOnceTheBridgeServesOne() {
        // A message whose web view is nil comes from a web view that was
        // released before the message was handled (issue #318). Once the
        // bridge serves a web view, the message must be refused instead of
        // passing the identity check unattributed.
        let bridge = Bridge()
        let served = WKWebView(frame: .zero)
        XCTAssertTrue(bridge.adopt(served), "The first web view is adopted")
        XCTAssertFalse(bridge.adopt(nil), "A message without a web view is refused once the bridge serves one")
        XCTAssertTrue(bridge.adopt(served), "The served web view is still accepted")
        XCTAssertFalse(bridge.adopt(WKWebView(frame: .zero)), "Another web view is still refused")
    }

    @MainActor
    func testAMessageWithoutAWebViewIsRefusedBeforeTheBridgeServesOne() {
        // Before any message adopts a web view, a message without one is
        // refused too: it cannot be attributed to a web view. The first
        // message from a live web view still adopts it afterwards.
        let bridge = Bridge()
        XCTAssertFalse(bridge.adopt(nil), "A message without a web view is refused before the bridge serves one")
        let first = WKWebView(frame: .zero)
        XCTAssertTrue(bridge.adopt(first), "A live web view is still adopted afterwards")
        XCTAssertTrue(bridge.adopt(first), "The adopted web view keeps its place")
        XCTAssertFalse(bridge.adopt(nil), "A message without a web view stays refused")
    }

    @MainActor
    func testADetachedBridgeSendsNothingToThePage() async throws {
        let log = KindLog()
        let bridge = Bridge(options: .init(onDiagnostic: { log.kinds.append($0.kind) }))
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        // No page has connected, so a call and an event wait in the queue.
        // The call's timeout is disabled: only the detach can settle it, and
        // `awaitSettled` bounds the wait.
        let queued = Task { @MainActor in
            try await bridge.call("app.ping", timeout: .zero)
        }
        defer { queued.cancel() }
        try bridge.emit("page.changed")
        let clock = ContinuousClock()
        let limit = clock.now.advanced(by: .seconds(5))
        while bridge.core.queuedMessageCount != 2 {
            guard clock.now < limit else {
                return XCTFail("The queue holds \(bridge.core.queuedMessageCount) message(s); expected 2")
            }
            await Task.yield()
        }

        // The detach settles the queued call with Not connected, since its
        // response can no longer arrive, and drops the queued event.
        bridge.detach()
        do {
            try await awaitSettled(queued, "the queued call")
            XCTFail("The queued call should have failed")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.notConnected)
        }
        XCTAssertEqual(bridge.core.queuedMessageCount, 0)
        XCTAssertEqual(log.kinds, [.eventDropped])

        // Later calls fail at once instead of waiting for a handshake that
        // cannot come, and later events are dropped silently: an intentional
        // detach is not a protocol problem. A second detach is a no-op.
        log.kinds.removeAll()
        let later = Task { @MainActor in
            try await bridge.call("app.ping", timeout: .zero)
        }
        defer { later.cancel() }
        do {
            try await awaitSettled(later, "the call after the detach")
            XCTFail("A call after the detach should have failed")
        } catch let error as BridgeError {
            XCTAssertEqual(error, BridgeError(code: ErrorCode.notConnected, message: "Not connected: the bridge was detached"))
        }
        try bridge.emit("page.changed")
        bridge.detach()
        XCTAssertEqual(bridge.core.queuedMessageCount, 0)
        XCTAssertEqual(log.kinds, [])
    }

    // MARK: - Sending (native → JS)

    /// What the simulated page does with one request.
    private enum PageAnswer {
        case result(JSONValue)
        case error(BridgeError)
    }

    /// A stub of the delivery channel (native → JS): it records what the page
    /// receives, in order, and answers requests like the page's bridge would.
    @MainActor
    private final class PageStub {
        private(set) var delivered: [String] = []
        /// The pings of the connection check, kept apart from `delivered`.
        private(set) var pings: [String] = []
        /// The page's methods, by name. An absent method is answered -32601,
        /// like the JS bridge.
        var methods: [String: @MainActor (JSONValue?) -> PageAnswer] = [:]
        private let bridge: Bridge

        init(bridge: Bridge) {
            self.bridge = bridge
            bridge.core.deliver = { [weak self, bridge] text, callId, failOnMissingReceiver, completion in
                guard let self else { return }
                if text.contains("slimbridge.ping") {
                    self.pings.append(text)
                    completion(true, nil)
                    return
                }
                self.delivered.append(text)
                // The stub cannot fail a delivery; the page received it.
                // (A missing receive function is the real transport's concern;
                // `failOnMissingReceiver` is ignored here.)
                _ = failOnMissingReceiver
                completion(true, nil)
                if let reply = Self.reply(to: text, methods: self.methods) {
                    // A response: the page sends it through the message
                    // channel, off the delivery completion.
                    Task { @MainActor in
                        _ = await bridge.core.receive(reply, isMainFrame: true, origin: nil)
                    }
                }
            }
        }

        /// The reply the page sends for one delivered message, or `nil` for
        /// messages the page does not answer (events, the hello result).
        private static func reply(
            to text: String, methods: [String: @MainActor (JSONValue?) -> PageAnswer]
        ) -> String? {
            guard let value = try? JSONParser.parse(text), case .object(let members) = value,
                  !members.keys.contains("result"), !members.keys.contains("error"),
                  case .string(let id)? = members["id"],
                  case .string(let method)? = members["method"] else {
                return nil
            }
            // The page bridge does not answer the native side's own messages
            // for the reserved module: the hello is answered by the core.
            guard !method.hasPrefix("slimbridge.") else { return nil }
            if let handler = methods[method] {
                switch handler(members["params"]) {
                case .result(let value):
                    return ProtocolRules.successResponse(id: id, resultText: value.jsonText)
                case .error(let error):
                    return ProtocolRules.errorResponse(id: id, error: error)
                }
            }
            return ProtocolRules.errorResponse(
                id: id,
                error: BridgeError(code: ErrorCode.methodNotFound, message: "Method not found: \(method)"))
        }
    }

    /// Like `connectedBridge()`, but with a `PageStub` installed before the
    /// handshake, so that the hello result on the delivery channel is
    /// recorded too.
    @MainActor
    private func connectedBridgeWithPage() async throws -> (Bridge, PageStub) {
        let bridge = Bridge()
        try allowTestModules(bridge)
        // As in `connectedBridge()`: delivery is allowed for the page the
        // stub stands in for, which has no recorded origin.
        try bridge.setDeliveryAllowedOrigins(.anyOrigin)
        let page = PageStub(bridge: bridge)
        let reply = await bridge.core.receive(#"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#, isMainFrame: true, origin: Self.origin)
        // The page received the hello result over the delivery channel, so
        // there is no reply: one response per request (spec §4).
        XCTAssertNil(reply)
        XCTAssertEqual(page.delivered, [#"{"id":"js-0","result":{"version":1}}"#])
        // The page is connected, and answers the ping that follows.
        XCTAssertEqual(page.pings, [#"{"id":"native-ping-1","method":"slimbridge.ping"}"#])
        _ = await bridge.core.receive(
            #"{"id":"native-ping-1","error":{"code":-32601,"message":"Method not found: slimbridge.ping"}}"#,
            isMainFrame: true, origin: Self.origin)
        return (bridge, page)
    }

    @MainActor
    func testACallRefusesAnInvalidOrReservedName() async throws {
        let bridge = Bridge()
        let invalidNames = [
            "math", "math.", ".math", "math add", "Math.add", "math..add",
            String(repeating: "a", count: 129) + ".b",
        ]
        for name in invalidNames {
            // The call is made in a task that is cancelled on cleanup and awaited
            // with the shared `awaitSettled`: the name must be refused by
            // validation, and a regression that lets the call reach the queue (a
            // fresh bridge, no page, no timeout) must fail the test within the
            // test deadline instead of stalling CI.
            let call = Task { @MainActor in
                try await bridge.call(name, timeout: .zero)
            }
            defer { call.cancel() }
            do {
                _ = try await awaitSettled(call, "the refused call")
                XCTFail("call(\"\(name)\") should have been refused")
            } catch let error as BridgeValidationError {
                XCTAssertEqual(error, .invalidName(name))
            }
            XCTAssertThrowsError(try bridge.emit(name)) { error in
                XCTAssertEqual(error as? BridgeValidationError, .invalidName(name))
            }
        }
        for name in ["slimbridge.anything", "slimbridge.ready"] {
            // Bounded like the loop above: a regression that lets a reserved name
            // reach the queue must fail the test instead of stalling CI.
            let call = Task { @MainActor in
                try await bridge.call(name, timeout: .zero)
            }
            defer { call.cancel() }
            do {
                _ = try await awaitSettled(call, "the refused call")
                XCTFail("call(\"\(name)\") should have been refused")
            } catch let error as BridgeValidationError {
                XCTAssertEqual(error, .reservedName(name))
            }
            XCTAssertThrowsError(try bridge.emit(name)) { error in
                XCTAssertEqual(error as? BridgeValidationError, .reservedName(name))
            }
        }
    }

    @MainActor
    func testACallRefusesParamsThatAreNotAnObject() async throws {
        let bridge = Bridge()
        // Each call is made in a task that is cancelled on cleanup and awaited
        // with the shared `awaitSettled`: the params must be refused by
        // validation, and a regression that lets a call reach the queue (a fresh
        // bridge, no page, no timeout) must fail the test within the test
        // deadline instead of stalling CI.
        for params in [JSONValue.string("x"), .number("1"), .bool(true), .array([.number("1")]), .null] {
            let call = Task { @MainActor in
                try await bridge.call("math.add", params: params, timeout: .zero)
            }
            defer { call.cancel() }
            do {
                _ = try await awaitSettled(call, "the refused call")
                XCTFail("call with params \(params.jsonText) should have been refused")
            } catch let error as BridgeValidationError {
                XCTAssertEqual(error, .paramsNotAnObject)
            }
        }
        // A `Codable` type that encodes to something other than an object.
        do {
            let call = Task { @MainActor in
                try await bridge.call("math.add", params: [1, 2], timeout: .zero)
            }
            defer { call.cancel() }
            _ = try await awaitSettled(call, "the refused call")
            XCTFail("call with array params should have been refused")
        } catch let error as BridgeValidationError {
            XCTAssertEqual(error, .paramsNotAnObject)
        }
        // A throwing `encode(to:)` fails the call locally: nothing is sent.
        struct Failing: Encodable {
            func encode(to encoder: any Encoder) throws {
                throw BridgeError(code: 7, message: "Cannot encode")
            }
        }
        do {
            let call = Task { @MainActor in
                try await bridge.call("math.add", params: Failing(), timeout: .zero)
            }
            defer { call.cancel() }
            _ = try await awaitSettled(call, "the refused call")
            XCTFail("call with unencodable params should have been refused")
        } catch let error as BridgeValidationError {
            guard case .paramsEncodingFailed = error else {
                return XCTFail("Expected paramsEncodingFailed, got \(error)")
            }
        }
    }

    @MainActor
    func testATypedCallRefusesParamsThatNestDeeperThanTheLimit() async throws {
        // Spec §10.1: a request that nests deeper than the depth limit is
        // refused locally and never sent. Through the typed overloads the
        // refusal can come from two places, depending on the Foundation
        // version: `JSONParser.parse`'s tooDeep, which maps to -32003 like
        // the core's request guard, when the encoder writes the deep value;
        // or the encoder's own nesting limit (a params encoding failure)
        // when it refuses the value first — current Foundation enforces a
        // limit of its own that can sit below the parser's 512. Either way
        // the call must fail locally and the page must receive nothing.
        var params: Chain = .leaf
        for _ in 0...JSONParser.maxDepth { params = .link(params) }
        let (bridge, page) = try await connectedBridgeWithPage()
        // The call is made in a task that is cancelled on cleanup and awaited
        // with the shared `awaitSettled`: a regression that lets the call
        // reach the queue (no page method answers it, no timeout) must fail
        // the test within the test deadline instead of stalling CI.
        let call = Task { @MainActor in
            try await bridge.call("math.add", params: params, timeout: .zero)
        }
        defer { call.cancel() }
        do {
            try await awaitSettled(call, "the deep typed call")
            XCTFail("The call should have been refused")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.messageTooLarge)
        } catch let error as BridgeValidationError {
            // The encoder's own nesting limit refused the value first. The
            // failure must come from the encoder rejecting the deep value,
            // not from any other params encoding failure.
            guard case .paramsEncodingFailed(let detail) = error else {
                return XCTFail("Expected a params encoding failure, got \(error)")
            }
            XCTAssertTrue(
                detail.contains("EncodingError.invalidValue")
                    && detail.lowercased().contains("nested"),
                "The encoding failure should come from the encoder refusing the deep value, got: \(detail.prefix(200))")
        }
        // Only the hello result was ever delivered.
        XCTAssertEqual(page.delivered.count, 1)
    }

    func testTheParamsDepthLimitIsEnforcedOnTheEncodedText() throws {
        // Focused coverage of the depth-limit mapping in `CallCoding`:
        // current Foundation's `JSONEncoder` refuses values nested beyond
        // its own, lower limit before `JSONParser.parse` sees them, so the
        // -32003 mapping can only be exercised on the encoded text
        // directly. A request nested deeper than the limit is refused
        // locally instead of being sent for the page to drop (spec §10.1).
        let overTheLimit = String(repeating: "{\"a\":", count: JSONParser.maxDepth + 1) + "1"
            + String(repeating: "}", count: JSONParser.maxDepth + 1)
        XCTAssertThrowsError(try CallCoding.parseEncodedParams(overTheLimit)) { error in
            let bridgeError = error as? BridgeError
            XCTAssertEqual(bridgeError?.code, ErrorCode.messageTooLarge)
        }
        // The same object at the limit parses as is.
        let atTheLimit = String(repeating: "{\"a\":", count: JSONParser.maxDepth) + "1"
            + String(repeating: "}", count: JSONParser.maxDepth)
        let value = try CallCoding.parseEncodedParams(atTheLimit)
        guard case .object = value else {
            return XCTFail("The params at the limit should parse as an object")
        }
    }

    @MainActor
    func testATypedCallPreservesAValidationErrorThrownByACustomEncoder() async throws {
        // A custom `encode(to:)` may throw its own `BridgeValidationError`:
        // both typed overloads must propagate it unchanged, keeping its case
        // and payload, instead of wrapping it in a fresh `.paramsEncodingFailed`.
        struct CustomFailure: Encodable {
            func encode(to encoder: any Encoder) throws {
                throw BridgeValidationError.paramsEncodingFailed("custom detail")
            }
        }
        let bridge = Bridge()
        // Each call is made in a task that is cancelled on cleanup and awaited
        // with the shared `awaitSettled`: the params must be refused by
        // validation, and a regression that lets a call reach the queue must
        // fail the test within the test deadline instead of stalling CI.
        let withResult = Task { @MainActor in
            try await bridge.call("math.add", params: CustomFailure(), timeout: .zero) as Int
        }
        defer { withResult.cancel() }
        do {
            _ = try await awaitSettled(withResult, "the refused call")
            XCTFail("call with a throwing encoder should have been refused")
        } catch let error as BridgeValidationError {
            XCTAssertEqual(error, .paramsEncodingFailed("custom detail"))
        }
        let withoutResult = Task { @MainActor in
            try await bridge.call("math.add", params: CustomFailure(), timeout: .zero)
        }
        defer { withoutResult.cancel() }
        do {
            _ = try await awaitSettled(withoutResult, "the refused call")
            XCTFail("call with a throwing encoder should have been refused")
        } catch let error as BridgeValidationError {
            XCTAssertEqual(error, .paramsEncodingFailed("custom detail"))
        }
    }

    @MainActor
    func testACallRefusesANegativeTimeout() async throws {
        let bridge = Bridge()
        // Each call is made in a task that is cancelled on cleanup and awaited
        // with the shared `awaitSettled`: the timeout must be refused by
        // validation, and a regression that lets a call reach the queue (a fresh
        // bridge, no page, and a negative timeout schedules no timer) must fail
        // the test within the test deadline instead of stalling CI.
        do {
            let call = Task { @MainActor in
                try await bridge.call("math.add", timeout: .seconds(-1))
            }
            defer { call.cancel() }
            _ = try await awaitSettled(call, "the refused call")
            XCTFail("call with a negative timeout should have been refused")
        } catch let error as BridgeValidationError {
            XCTAssertEqual(error, .invalidTimeout)
        }
        do {
            let call = Task { @MainActor in
                try await bridge.call("math.add", params: ["a": 1], timeout: .milliseconds(-1))
            }
            defer { call.cancel() }
            _ = try await awaitSettled(call, "the refused call")
            XCTFail("call with a negative timeout should have been refused")
        } catch let error as BridgeValidationError {
            XCTAssertEqual(error, .invalidTimeout)
        }
    }

    @MainActor
    func testAnEmitRefusesDataThatCannotBeWrittenAsJSON() async throws {
        let bridge = Bridge()
        for data in [JSONValue.number("NaN"), ["n": .number("0x10")], ["a": [.number("1.")]]] {
            XCTAssertThrowsError(try bridge.emit("page.changed", data: data)) { error in
                XCTAssertEqual(error as? BridgeValidationError, .invalidData)
            }
        }
        // An event the size limit refuses is a protocol error, not a
        // validation error: the name and the data were otherwise fine.
        do {
            try bridge.emit(
                "page.changed",
                data: ["pad": .string(String(repeating: "x", count: Bridge.defaultMaxMessageSize))])
            XCTFail("The oversized event should have been refused")
        } catch let error as BridgeError {
            XCTAssertEqual(error.code, ErrorCode.messageTooLarge)
        }
    }

    @MainActor
    func testAnEmitDataOfNilOmitsTheMemberAndNullSendsNull() async throws {
        let (bridge, page) = try await connectedBridgeWithPage()
        try bridge.emit("page.changed")
        try bridge.emit("page.changed", data: .null)
        // The hello result went first, through the same channel.
        XCTAssertEqual(
            page.delivered,
            [#"{"id":"js-0","result":{"version":1}}"#, #"{"event":"page.changed"}"#, #"{"event":"page.changed","data":null}"#])
    }

    @MainActor
    func testACallSendsTheRequestAndReturnsThePagesAnswer() async throws {
        let (bridge, page) = try await connectedBridgeWithPage()
        page.methods["echo.value"] = { params in .result(params ?? .object([:])) }
        page.methods["app.ping"] = { _ in .result(.null) }
        page.methods["app.fail"] = { _ in
            .error(BridgeError(code: 1001, message: "Failed on purpose", data: ["reason": "test"]))
        }

        // The request keeps the params as given, and the result comes back.
        // Each call whose timeout is disabled is made in a task that is
        // cancelled on cleanup and awaited with the shared `awaitSettled`: a
        // regression that never settles it must fail the test within the test
        // deadline instead of hanging the CI job.
        let echo = Task { @MainActor in
            try await bridge.call("echo.value", params: ["a": 1, "b": "x"])
        }
        defer { echo.cancel() }
        let result = try await awaitSettled(echo, "the echo.value call")
        XCTAssertEqual(result, ["a": 1, "b": "x"])
        XCTAssertEqual(
            page.delivered.last,
            #"{"id":"native-1","method":"echo.value","params":{"a":1,"b":"x"}}"#)

        // No params member for no params; a handler that returns nothing
        // answers null, which comes back as `null`.
        let ping = Task { @MainActor in
            try await bridge.call("app.ping", params: JSONValue?.none)
        }
        defer { ping.cancel() }
        let null: JSONValue = try await awaitSettled(ping, "the app.ping call")
        XCTAssertEqual(null, .null)
        XCTAssertEqual(page.delivered.last, #"{"id":"native-2","method":"app.ping"}"#)

        // The page's error object, data included, becomes the thrown error.
        let fail = Task { @MainActor in
            try await bridge.call("app.fail", params: nil, timeout: .zero)
        }
        defer { fail.cancel() }
        do {
            _ = try await awaitSettled(fail, "the app.fail call")
            XCTFail("The page answered with an error")
        } catch let error as BridgeError {
            XCTAssertEqual(error, BridgeError(code: 1001, message: "Failed on purpose", data: ["reason": "test"]))
        }
        XCTAssertEqual(page.delivered.last, #"{"id":"native-3","method":"app.fail"}"#)

        // A method the page did not register is answered -32601, like the
        // JS bridge.
        let zoom = Task { @MainActor in
            try await bridge.call("camera.zoom", params: nil, timeout: .zero)
        }
        defer { zoom.cancel() }
        do {
            _ = try await awaitSettled(zoom, "the camera.zoom call")
            XCTFail("The page should have answered Method not found")
        } catch let error as BridgeError {
            XCTAssertEqual(error, BridgeError(code: ErrorCode.methodNotFound, message: "Method not found: camera.zoom"))
        }
    }

    struct Echoed: Codable, Equatable, Sendable {
        var text: String
        var count: Int
    }

    /// A params value that nests as deep as its chain is long, for the depth
    /// limit of the typed `call` overloads (spec §10.1).
    indirect enum Chain: Encodable, Sendable {
        case link(Chain)
        case leaf
    }

    struct Profile: Decodable, Equatable, Sendable {
        var name: String
        var path: String
    }

    @MainActor
    func testTheTypedCallOverloadsEncodeParamsAndDecodeTheResult() async throws {
        let (bridge, page) = try await connectedBridgeWithPage()
        page.methods["echo.value"] = { params in .result(params ?? .object([:])) }
        page.methods["app.info"] = { _ in .result(["name": "bridge", "path": "a/b"]) }

        // Each call whose timeout is disabled is made in a task that is
        // cancelled on cleanup and awaited with the shared `awaitSettled`: a
        // regression that never settles it must fail the test within the test
        // deadline instead of hanging the CI job.
        let echo = Task { @MainActor in
            // The annotation picks the `(P: Encodable, R: Decodable)` overload:
            // inside the task, the result type is not inferred from outside.
            let echoed: Echoed = try await bridge.call("echo.value", params: Echoed(text: "x", count: 1), timeout: .zero)
            return echoed
        }
        defer { echo.cancel() }
        let echoed: Echoed = try await awaitSettled(echo, "the echo.value call")
        XCTAssertEqual(echoed, Echoed(text: "x", count: 1))
        XCTAssertEqual(
            page.delivered.last,
            #"{"id":"native-1","method":"echo.value","params":{"count":1,"text":"x"}}"#)

        let info = Task { @MainActor in
            // The annotation picks the `(R: Decodable)` overload: inside the
            // task, the result type is not inferred from outside.
            let profile: Profile = try await bridge.call("app.info", timeout: .zero)
            return profile
        }
        defer { info.cancel() }
        let profile: Profile = try await awaitSettled(info, "the app.info call")
        XCTAssertEqual(profile, Profile(name: "bridge", path: "a/b"))

        // A result that does not decode is a local validation failure, with
        // the coding path, like the handler side's -32602 `data.path`.
        page.methods["app.info"] = { _ in .result(["name": 5]) }
        let bad = Task { @MainActor in
            // The annotation picks the `(R: Decodable)` overload: inside the
            // task, the result type is not inferred from outside.
            let decoded: Profile = try await bridge.call("app.info", timeout: .zero)
            return decoded
        }
        defer { bad.cancel() }
        do {
            let decoded: Profile = try await awaitSettled(bad, "the undecodable result call")
            _ = decoded
            XCTFail("The result should not have decoded")
        } catch let error as BridgeValidationError {
            XCTAssertEqual(error, .invalidResult("name"))
        }

        // A void call ignores the page's result.
        page.methods["app.info"] = { _ in .result(.string("ignored")) }
        let ignored = Task { @MainActor in
            try await bridge.call("app.info", params: ["ignored": true], timeout: .zero)
        }
        defer { ignored.cancel() }
        try await awaitSettled(ignored, "the void app.info call")
        page.methods["app.ping"] = { _ in .result(.string("ignored")) }
        let ignoredPing = Task { @MainActor in
            try await bridge.call("app.ping", timeout: .zero)
        }
        defer { ignoredPing.cancel() }
        try await awaitSettled(ignoredPing, "the void app.ping call")
    }
}
