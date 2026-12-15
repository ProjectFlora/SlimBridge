import Foundation
import XCTest
@testable import SlimBridge

/// One test per row of spec §11 and rule of spec §13, through `BridgeCore.receive`.
final class BridgeCoreTests: XCTestCase {
    // MARK: - Helpers

    /// Records that a handler ran.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func set() { lock.withLock { value = true } }

        var isSet: Bool { lock.withLock { value } }
    }

    @MainActor
    private final class DiagnosticLog {
        var items: [Diagnostic] = []
    }

    @MainActor
    private final class Harness {
        private let log: DiagnosticLog
        let core: BridgeCore

        /// The origin of the test page.
        nonisolated static let origin = WebOrigin(parsing: "https://example.com")

        init(maxMessageSize: Int = 1_048_576) {
            let log = DiagnosticLog()
            self.log = log
            core = BridgeCore(maxMessageSize: maxMessageSize, onDiagnostic: { log.items.append($0) })
            // Every module the tests use allows the test page's origin,
            // except `wallet`, which the origin tests use as a module without
            // an allowlist.
            for module in ["auth", "camera", "device", "file", "math"] {
                try! core.setAllowedOrigins(.origins(["https://example.com"]), forModule: module)
            }
        }

        var diagnostics: [Diagnostic] { log.items }

        var kinds: [Diagnostic.Kind] { diagnostics.map(\.kind) }

        /// Sends `text` and returns the parsed reply, or `nil` for no reply.
        func send(_ text: String, isMainFrame: Bool = true, origin: WebOrigin? = Harness.origin) async throws -> JSONValue? {
            guard let reply = await core.receive(text, isMainFrame: isMainFrame, origin: origin) else { return nil }
            return try JSONParser.parse(reply)
        }

        func connect() async throws {
            let reply = try await send(#"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#)
            XCTAssertEqual(reply, ["id": "js-0", "result": ["version": 1]])
        }
    }

    private static func error(_ id: String, _ code: Int32, _ message: String, data: JSONValue? = nil) -> JSONValue {
        var object: [JSONValue.Key: JSONValue] = ["code": .number(String(code)), "message": .string(message)]
        if let data { object["data"] = data }
        return ["id": .string(id), "error": .object(object)]
    }

    @MainActor
    private func connectedHarness(maxMessageSize: Int = 1_048_576) async throws -> Harness {
        let harness = Harness(maxMessageSize: maxMessageSize)
        try harness.core.register("math.add") { params in
            guard case .object(let members)? = params,
                  case .number(let a)? = members["a"], case .number(let b)? = members["b"],
                  let x = Int(a), let y = Int(b) else {
                throw BridgeError(code: ErrorCode.invalidParams, message: "Invalid params")
            }
            return String(x + y)
        }
        try await harness.connect()
        return harness
    }

    // MARK: - Dropped messages

    @MainActor
    func testDropsAMessageThatIsNotAString() async {
        let harness = Harness()
        let reply = await harness.core.receive(42, isMainFrame: true, origin: Harness.origin)
        XCTAssertNil(reply)
        XCTAssertEqual(harness.kinds, [.invalidMessage])
    }

    @MainActor
    func testDropsAMessageOverTheLimit() async throws {
        let harness = Harness()
        let padding = String(repeating: "x", count: 1_048_576)
        let reply = try await harness.send(#"{"id":"js-1","method":"math.add","pad":"\#(padding)"}"#)
        XCTAssertNil(reply)
        XCTAssertEqual(harness.kinds, [.messageTooLarge])
    }

    @MainActor
    func testAcceptsAMessageAtTheLimit() async throws {
        let harness = Harness()
        let prefix = #"{"id":"js-1","method":"math.add","pad":""#
        let suffix = #""}"#
        let padding = String(repeating: "x", count: 1_048_576 - prefix.utf8.count - suffix.utf8.count)
        let reply = try await harness.send(prefix + padding + suffix)
        XCTAssertEqual(reply, Self.error("js-1", -32004, "Not connected: the handshake is not complete"))
    }

    @MainActor
    func testDropsInvalidJSON() async throws {
        let harness = Harness()
        let reply = try await harness.send(#"{"id":"js-1","method":"math.add""#)
        XCTAssertNil(reply)
        XCTAssertEqual(harness.kinds, [.parseError])
    }

    @MainActor
    func testDropsDuplicateMembersAtDepthEvenWithAnId() async throws {
        let harness = try await connectedHarness()
        let reply = try await harness.send(#"{"id":"js-1","method":"math.add","params":{"a":1,"a":2,"b":3}}"#)
        XCTAssertNil(reply)
        XCTAssertEqual(harness.kinds, [.duplicateMember])
    }

    @MainActor
    func testDropsANonObject() async throws {
        let harness = Harness()
        for text in ["[]", "1", "\"x\"", "null"] {
            let reply = try await harness.send(text)
            XCTAssertNil(reply)
        }
        XCTAssertEqual(harness.kinds, [.notAnObject, .notAnObject, .notAnObject, .notAnObject])
    }

    @MainActor
    func testDropsAMessageNestedDeeperThanTheLimit() async throws {
        let harness = try await connectedHarness()
        // Spec §10: deeper than the implementation's limit, dropped like an
        // oversized message, and not reported as a parse error (-32700). The
        // request object and its params object count toward the limit, so the
        // nesting sits inside an otherwise valid request: at the limit it is
        // answered, one level deeper it is dropped.
        let deep = #"{"id":"js-1","method":"math.add","params":{"a":1,"b":2,"x":"#
            + String(repeating: "[", count: JSONParser.maxDepth - 1) + "1"
            + String(repeating: "]", count: JSONParser.maxDepth - 1) + "}}"
        let reply = try await harness.send(deep)
        XCTAssertNil(reply)
        XCTAssertEqual(harness.kinds, [.tooDeep])
        // The same message one level shallower nests exactly at the limit and
        // is answered: the handler sums a and b.
        let ok = #"{"id":"js-1","method":"math.add","params":{"a":1,"b":2,"x":"#
            + String(repeating: "[", count: JSONParser.maxDepth - 2) + "1"
            + String(repeating: "]", count: JSONParser.maxDepth - 2) + "}}"
        let accepted = try await harness.send(ok)
        XCTAssertEqual(accepted, ["id": "js-1", "result": .number("3")])
        XCTAssertEqual(harness.kinds, [.tooDeep])
    }

    @MainActor
    func testDropsARequestWithoutAValidId() async throws {
        let harness = try await connectedHarness()
        let texts = [
            #"{"method":"math.add"}"#,
            #"{"id":1,"method":"math.add"}"#,
            #"{"id":"","method":"math.add"}"#,
            #"{"id":"a b","method":"math.add"}"#,
            #"{"id":"\#(String(repeating: "x", count: 65))","method":"math.add"}"#,
            #"{"id":"js-1\n","method":"math.add"}"#,
            #"{"id":null,"method":"BAD"}"#,
        ]
        for text in texts {
            let reply = try await harness.send(text)
            XCTAssertNil(reply, text)
        }
        XCTAssertEqual(harness.kinds, Array(repeating: .missingId, count: texts.count))
    }

    // MARK: - Invalid requests

    @MainActor
    func testAnswersAnInvalidMethodNameWithInvalidMessage() async throws {
        let harness = try await connectedHarness()
        for method in [#""getInfo""#, #""Device.getInfo""#, #""device.get_info""#, #""device.getInfo\n""#, "1", "null"] {
            let reply = try await harness.send(#"{"id":"js-1","method":\#(method)}"#)
            XCTAssertEqual(reply, Self.error("js-1", -32600, "Invalid message: method is not a valid name"), method)
        }
        let long = "a." + String(repeating: "b", count: 127)
        let reply = try await harness.send(#"{"id":"js-2","method":"\#(long)"}"#)
        XCTAssertEqual(reply, Self.error("js-2", -32600, "Invalid message: method is not a valid name"))
    }

    @MainActor
    func testAnswersSeveralKindsWithInvalidMessageBeforeInvalidParams() async throws {
        let harness = try await connectedHarness()
        let reply = try await harness.send(#"{ "id": "js-1", "method": "device.getInfo", "params": [], "event": "device.changed" }"#)
        XCTAssertEqual(reply, Self.error("js-1", -32600, "Invalid message: members of several kinds"))
        let withResult = try await harness.send(#"{"id":"js-2","method":"math.add","result":1}"#)
        XCTAssertEqual(withResult, Self.error("js-2", -32600, "Invalid message: members of several kinds"))
    }

    @MainActor
    func testAnswersParamsThatAreNotAnObjectWithInvalidParams() async throws {
        let harness = try await connectedHarness()
        for params in ["[]", "null", "1", "\"x\""] {
            let reply = try await harness.send(#"{"id":"js-1","method":"math.add","params":\#(params)}"#)
            XCTAssertEqual(reply, Self.error("js-1", -32602, "Invalid params: params must be an object"), params)
        }
    }

    // MARK: - Handshake

    @MainActor
    func testAnswersARequestBeforeTheHandshakeWithNotConnected() async throws {
        let harness = Harness()
        try harness.core.register("math.add") { _ in "0" }
        let reply = try await harness.send(#"{"id":"js-1","method":"math.add"}"#)
        XCTAssertEqual(reply, Self.error("js-1", -32004, "Not connected: the handshake is not complete"))
        // Not connected comes before Method not found.
        let unknown = try await harness.send(#"{"id":"js-2","method":"camera.zoom"}"#)
        XCTAssertEqual(unknown, Self.error("js-2", -32004, "Not connected: the handshake is not complete"))
        let reserved = try await harness.send(#"{"id":"js-3","method":"slimbridge.foo"}"#)
        XCTAssertEqual(reserved, Self.error("js-3", -32004, "Not connected: the handshake is not complete"))
    }

    @MainActor
    func testHelloChoosesVersionOne() async throws {
        let harness = Harness()
        let reply = try await harness.send(#"{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1,2]}}"#)
        XCTAssertEqual(reply, ["id": "js-1", "result": ["version": 1]])
        XCTAssertTrue(harness.core.isHandshakeComplete)
    }

    @MainActor
    func testHelloWithoutACommonVersionIsAMismatch() async throws {
        let harness = Harness()
        let reply = try await harness.send(#"{"id":"js-1","method":"slimbridge.hello","params":{"versions":[2]}}"#)
        XCTAssertEqual(reply, Self.error("js-1", -32005, "Unsupported protocol version: no version in common", data: ["versions": [1]]))
        XCTAssertFalse(harness.core.isHandshakeComplete)
        // The mismatch does not complete the handshake.
        let call = try await harness.send(#"{"id":"js-2","method":"math.add"}"#)
        XCTAssertEqual(call, Self.error("js-2", -32004, "Not connected: the handshake is not complete"))
    }

    @MainActor
    func testLaterHellosKeepTheFixedVersion() async throws {
        let harness = try await connectedHarness()
        let again = try await harness.send(#"{"id":"b-1","method":"slimbridge.hello","params":{"versions":[2,1]}}"#)
        XCTAssertEqual(again, ["id": "b-1", "result": ["version": 1]])
        let other = try await harness.send(#"{"id":"b-2","method":"slimbridge.hello","params":{"versions":[2]}}"#)
        XCTAssertEqual(other, Self.error("b-2", -32005, "Unsupported protocol version: no version in common", data: ["versions": [1]]))
        XCTAssertTrue(harness.core.isHandshakeComplete)
    }

    @MainActor
    func testHelloWithInvalidVersionsIsInvalidParams() async throws {
        let harness = Harness()
        let cases = [
            #"{"id":"js-1","method":"slimbridge.hello"}"#,
            #"{"id":"js-1","method":"slimbridge.hello","params":{}}"#,
            #"{"id":"js-1","method":"slimbridge.hello","params":{"versions":[]}}"#,
            #"{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1,1]}}"#,
            #"{"id":"js-1","method":"slimbridge.hello","params":{"versions":[0]}}"#,
            #"{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1.5]}}"#,
            #"{"id":"js-1","method":"slimbridge.hello","params":{"versions":[2147483648]}}"#,
            #"{"id":"js-1","method":"slimbridge.hello","params":{"versions":["1"]}}"#,
            #"{"id":"js-1","method":"slimbridge.hello","params":{"versions":1}}"#,
        ]
        for text in cases {
            let reply = try await harness.send(text)
            XCTAssertEqual(reply, Self.error(
                "js-1", -32602, "Invalid params: versions must be a non-empty array of unique positive integers"), text)
        }
        XCTAssertFalse(harness.core.isHandshakeComplete)
    }

    @MainActor
    func testHelloReadsVersionsByValue() async throws {
        for versions in ["1.0", "1e0", "10E-1", "0.1e1", "1.000e+0"] {
            let harness = Harness()
            let text = #"{"id":"js-1","method":"slimbridge.hello","params":{"versions":["# + versions + "]}}"
            let reply = try await harness.send(text)
            XCTAssertEqual(reply, ["id": "js-1", "result": ["version": 1]], versions)
        }
        // The same value spelled twice is not unique.
        let harness = Harness()
        let reply = try await harness.send(#"{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1,1.0]}}"#)
        XCTAssertEqual(reply, Self.error(
            "js-1", -32602, "Invalid params: versions must be a non-empty array of unique positive integers"))
    }

    @MainActor
    func testAcceptsTheLargestVersion() async throws {
        let harness = Harness()
        let reply = try await harness.send(#"{"id":"js-1","method":"slimbridge.hello","params":{"versions":[2147483647,1]}}"#)
        XCTAssertEqual(reply, ["id": "js-1", "result": ["version": 1]])
    }

    @MainActor
    func testANewPageNeedsANewHandshake() async throws {
        let harness = try await connectedHarness()
        harness.core.startPage(token: nil)
        let reply = try await harness.send(#"{"id":"js-1","method":"math.add","params":{"a":1,"b":2}}"#)
        XCTAssertEqual(reply, Self.error("js-1", -32004, "Not connected: the handshake is not complete"))
        try await harness.connect()
        let after = try await harness.send(#"{"id":"js-2","method":"math.add","params":{"a":1,"b":2}}"#)
        XCTAssertEqual(after, ["id": "js-2", "result": 3])
    }

    // MARK: - Method lookup and dispatch

    @MainActor
    func testUnregisteredAndReservedMethodsAreNotFound() async throws {
        let harness = try await connectedHarness()
        let unknown = try await harness.send(#"{"id":"js-1","method":"camera.zoom"}"#)
        XCTAssertEqual(unknown, Self.error("js-1", -32601, "Method not found: camera.zoom"))
        let reserved = try await harness.send(#"{"id":"js-2","method":"slimbridge.foo"}"#)
        XCTAssertEqual(reserved, Self.error("js-2", -32601, "Method not found: slimbridge.foo"))
        harness.core.unregister("math.add")
        let removed = try await harness.send(#"{"id":"js-3","method":"math.add"}"#)
        XCTAssertEqual(removed, Self.error("js-3", -32601, "Method not found: math.add"))
    }

    @MainActor
    func testDispatchesAndPassesParams() async throws {
        let harness = try await connectedHarness()
        let reply = try await harness.send(#"{"id":"js-1","method":"math.add","params":{"a":1,"b":2},"trace":"x"}"#)
        XCTAssertEqual(reply, ["id": "js-1", "result": 3])
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testAbsentParamsReachTheHandlerAsNil() async throws {
        let harness = try await connectedHarness()
        try harness.core.register("device.getInfo") { params in
            params == nil ? #""absent""# : params!.jsonText
        }
        let absent = try await harness.send(#"{"id":"js-1","method":"device.getInfo"}"#)
        XCTAssertEqual(absent, ["id": "js-1", "result": "absent"])
    }

    @MainActor
    func testBridgeErrorIsSentAsIs() async throws {
        let harness = try await connectedHarness()
        try harness.core.register("camera.takePhoto") { _ in
            throw BridgeError(code: 1001, message: "Camera permission denied", data: ["permission": "camera"])
        }
        let reply = try await harness.send(#"{"id":"js-1","method":"camera.takePhoto"}"#)
        XCTAssertEqual(reply, Self.error("js-1", 1001, "Camera permission denied", data: ["permission": "camera"]))
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testOtherErrorsBecomeInternalErrorWithoutDetails() async throws {
        struct Secret: Error { let token = "s3cr3t" }
        let harness = try await connectedHarness()
        try harness.core.register("auth.login") { _ in throw Secret() }
        let reply = try await harness.send(#"{"id":"js-1","method":"auth.login"}"#)
        XCTAssertEqual(reply, Self.error("js-1", -32603, "Internal error"))
        XCTAssertEqual(harness.kinds, [.handlerError])
        XCTAssertTrue(harness.diagnostics.first?.error is Secret)
    }

    @MainActor
    func testAnOversizedResultBecomesMessageTooLarge() async throws {
        let harness = try await connectedHarness()
        let big = JSONValue.quoted(String(repeating: "x", count: 1_048_576))
        try harness.core.register("file.read") { _ in big }
        let reply = try await harness.send(#"{"id":"js-9","method":"file.read"}"#)
        XCTAssertEqual(reply, Self.error("js-9", -32003, "Message too large: the result exceeds 1048576 bytes"))
        XCTAssertEqual(harness.kinds, [.responseTooLarge])
    }

    @MainActor
    func testAnOversizedErrorBecomesMessageTooLargeWithoutData() async throws {
        let harness = try await connectedHarness()
        let big = String(repeating: "x", count: 1_048_576)
        try harness.core.register("file.read") { _ in
            throw BridgeError(code: 7, message: "Failed", data: .string(big))
        }
        let reply = try await harness.send(#"{"id":"js-9","method":"file.read"}"#)
        XCTAssertEqual(reply, Self.error("js-9", -32003, "Message too large: the error exceeds 1048576 bytes"))
    }

    @MainActor
    func testADeepResultBecomesMessageTooLarge() async throws {
        let harness = try await connectedHarness()
        // A result 512 levels deep makes the response 513 (spec §10.1).
        let deep = String(repeating: "[", count: JSONParser.maxDepth) + "1" + String(repeating: "]", count: JSONParser.maxDepth)
        try harness.core.register("file.read") { _ in deep }
        let reply = try await harness.send(#"{"id":"js-9","method":"file.read"}"#)
        XCTAssertEqual(
            reply, Self.error("js-9", -32003, "Message too large: the result nests deeper than \(JSONParser.maxDepth) levels"))
        XCTAssertEqual(harness.kinds, [.responseTooLarge])
    }

    @MainActor
    func testAResultAtTheDepthLimitIsSent() async throws {
        let harness = try await connectedHarness()
        // A result 511 levels deep: the response is 512, the limit, so it is
        // sent unchanged.
        let deep = String(repeating: "[", count: JSONParser.maxDepth - 1) + "1" + String(repeating: "]", count: JSONParser.maxDepth - 1)
        let value = try JSONParser.parse(deep)
        try harness.core.register("file.read") { _ in deep }
        let reply = try await harness.send(#"{"id":"js-9","method":"file.read"}"#)
        XCTAssertEqual(reply, ["id": "js-9", "result": value])
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testADeepErrorBecomesMessageTooLargeWithoutData() async throws {
        let harness = try await connectedHarness()
        // `data` 511 levels deep: the error object and the response bring the
        // response to 513 levels (spec §10.1).
        let deep = String(repeating: "[", count: JSONParser.maxDepth - 1) + "1" + String(repeating: "]", count: JSONParser.maxDepth - 1)
        let data = try JSONParser.parse(deep)
        try harness.core.register("file.read") { _ in
            throw BridgeError(code: 7, message: "Failed", data: data)
        }
        let reply = try await harness.send(#"{"id":"js-9","method":"file.read"}"#)
        XCTAssertEqual(
            reply, Self.error("js-9", -32003, "Message too large: the error nests deeper than \(JSONParser.maxDepth) levels"))
        XCTAssertEqual(harness.kinds, [.responseTooLarge])
    }

    @MainActor
    func testAnErrorAtTheDepthLimitIsSentWithData() async throws {
        let harness = try await connectedHarness()
        // `data` 510 levels deep: the response is 512, the limit, so it is
        // sent unchanged, with its `data`.
        let deep = String(repeating: "[", count: JSONParser.maxDepth - 2) + "1" + String(repeating: "]", count: JSONParser.maxDepth - 2)
        let data = try JSONParser.parse(deep)
        try harness.core.register("file.read") { _ in
            throw BridgeError(code: 7, message: "Failed", data: data)
        }
        let reply = try await harness.send(#"{"id":"js-9","method":"file.read"}"#)
        XCTAssertEqual(reply, Self.error("js-9", 7, "Failed", data: data))
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testRejectsInvalidRegistrations() async throws {
        let harness = Harness()
        XCTAssertThrowsError(try harness.core.register("getInfo") { _ in "null" }) { error in
            XCTAssertEqual(error as? BridgeRegistrationError, .invalidName("getInfo"))
        }
        XCTAssertThrowsError(try harness.core.register("slimbridge.hello") { _ in "null" }) { error in
            XCTAssertEqual(error as? BridgeRegistrationError, .reservedName("slimbridge.hello"))
        }
        try harness.core.register("math.add") { _ in "null" }
        XCTAssertThrowsError(try harness.core.register("math.add") { _ in "null" }) { error in
            XCTAssertEqual(error as? BridgeRegistrationError, .alreadyRegistered("math.add"))
        }
    }

    // MARK: - Origins and frames

    private static let evil = WebOrigin(parsing: "https://evil.example")

    @MainActor
    func testRequestsFromOtherFramesAreNotAllowed() async throws {
        let harness = try await connectedHarness()
        // A subframe is refused whatever its origin, the allowed one included.
        let call = try await harness.send(#"{"id":"js-1","method":"math.add"}"#, isMainFrame: false)
        XCTAssertEqual(call, Self.error("js-1", -32000, "Origin not allowed: only the main frame may use the bridge"))
        let unknown = try await harness.send(#"{"id":"js-2","method":"camera.zoom"}"#, isMainFrame: false)
        XCTAssertEqual(unknown, Self.error("js-2", -32000, "Origin not allowed: only the main frame may use the bridge"))
        let hello = try await harness.send(#"{"id":"js-3","method":"slimbridge.hello","params":{"versions":[1]}}"#, isMainFrame: false)
        XCTAssertEqual(hello, Self.error("js-3", -32000, "Origin not allowed: only the main frame may use the bridge"))
        let event = try await harness.send(#"{"event":"page.changed"}"#, isMainFrame: false)
        XCTAssertNil(event)
        XCTAssertEqual(harness.kinds, [.notMainFrame, .notMainFrame, .notMainFrame, .notMainFrame])
    }

    @MainActor
    func testRequestsFromCrossOriginSubframesAreNotAllowed() async throws {
        let ran = Flag()
        let harness = try await connectedHarness()
        try harness.core.register("math.mark") { _ in ran.set(); return "null" }
        for origin in [Self.evil, nil] {
            let call = try await harness.send(#"{"id":"js-1","method":"math.mark"}"#, isMainFrame: false, origin: origin)
            XCTAssertEqual(call, Self.error("js-1", -32000, "Origin not allowed: only the main frame may use the bridge"))
        }
        XCTAssertFalse(ran.isSet)
        XCTAssertEqual(harness.kinds, [.notMainFrame, .notMainFrame])
    }

    @MainActor
    func testRequestsFromAnAllowedOriginAreDispatched() async throws {
        let harness = try await connectedHarness()
        // Origins are normalized: the default port and letter case do not matter.
        try harness.core.setAllowedOrigins(.origins(["HTTPS://Example.com:443/"]), forModule: "math")
        let reply = try await harness.send(#"{"id":"js-1","method":"math.add","params":{"a":1,"b":2}}"#)
        XCTAssertEqual(reply, ["id": "js-1", "result": 3])
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testRequestsFromADisallowedOriginAreNeverDispatched() async throws {
        let ran = Flag()
        let harness = try await connectedHarness()
        try harness.core.register("math.mark") { _ in ran.set(); return "null" }
        let call = try await harness.send(#"{"id":"js-1","method":"math.mark"}"#, origin: Self.evil)
        XCTAssertEqual(call, Self.error("js-1", -32000, "Origin not allowed: https://evil.example"))
        // The origin check comes before the lookup: an unknown method, in an
        // allowed module or in a module without an allowlist, gets -32000 too.
        let unknown = try await harness.send(#"{"id":"js-2","method":"math.zoom"}"#, origin: Self.evil)
        XCTAssertEqual(unknown, Self.error("js-2", -32000, "Origin not allowed: https://evil.example"))
        let otherModule = try await harness.send(#"{"id":"js-3","method":"wallet.pay"}"#, origin: Self.evil)
        XCTAssertEqual(otherModule, Self.error("js-3", -32000, "Origin not allowed: https://evil.example"))
        // Other ports and schemes are other origins.
        for text in ["https://example.com:8443", "http://example.com", "https://www.example.com"] {
            let reply = try await harness.send(#"{"id":"js-4","method":"math.mark"}"#, origin: WebOrigin(parsing: text))
            XCTAssertEqual(reply, Self.error("js-4", -32000, "Origin not allowed: \(text)"), text)
        }
        XCTAssertFalse(ran.isSet)
        XCTAssertEqual(harness.kinds, Array(repeating: .originNotAllowed, count: 6))
    }

    @MainActor
    func testAModuleWithoutAnAllowlistIsNotCallable() async throws {
        let ran = Flag()
        let harness = try await connectedHarness()
        try harness.core.register("wallet.pay") { _ in ran.set(); return "null" }
        let none = try await harness.send(#"{"id":"js-1","method":"wallet.pay"}"#)
        XCTAssertEqual(none, Self.error("js-1", -32000, "Origin not allowed: https://example.com"))

        try harness.core.setAllowedOrigins(.origins([]), forModule: "wallet")
        let empty = try await harness.send(#"{"id":"js-2","method":"wallet.pay"}"#)
        XCTAssertEqual(empty, Self.error("js-2", -32000, "Origin not allowed: https://example.com"))
        XCTAssertFalse(ran.isSet)

        // Allowlists are per module: `math` still serves the same origin.
        let math = try await harness.send(#"{"id":"js-3","method":"math.add","params":{"a":1,"b":1}}"#)
        XCTAssertEqual(math, ["id": "js-3", "result": 2])

        XCTAssertTrue(harness.core.removeAllowedOrigins(forModule: "math"))
        XCTAssertFalse(harness.core.removeAllowedOrigins(forModule: "math"))
        let removed = try await harness.send(#"{"id":"js-4","method":"math.add","params":{"a":1,"b":1}}"#)
        XCTAssertEqual(removed, Self.error("js-4", -32000, "Origin not allowed: https://example.com"))
    }

    @MainActor
    func testOpaqueOriginsMatchOnlyAnyOrigin() async throws {
        let harness = try await connectedHarness()
        let exact = try await harness.send(#"{"id":"js-1","method":"math.add","params":{"a":1,"b":2}}"#, origin: nil)
        XCTAssertEqual(exact, Self.error("js-1", -32000, "Origin not allowed: null"))

        try harness.core.setAllowedOrigins(.anyOrigin, forModule: "math")
        let opaque = try await harness.send(#"{"id":"js-2","method":"math.add","params":{"a":1,"b":2}}"#, origin: nil)
        XCTAssertEqual(opaque, ["id": "js-2", "result": 3])
        let other = try await harness.send(#"{"id":"js-3","method":"math.add","params":{"a":2,"b":2}}"#, origin: Self.evil)
        XCTAssertEqual(other, ["id": "js-3", "result": 4])
    }

    @MainActor
    func testTheSlimbridgeModuleIsNotSubjectToTheAllowlist() async throws {
        let harness = Harness()
        // Before the handshake, Not connected comes first (spec §11).
        let early = try await harness.send(#"{"id":"js-1","method":"wallet.pay"}"#, origin: Self.evil)
        XCTAssertEqual(early, Self.error("js-1", -32004, "Not connected: the handshake is not complete"))
        let hello = try await harness.send(#"{"id":"js-2","method":"slimbridge.hello","params":{"versions":[1]}}"#, origin: Self.evil)
        XCTAssertEqual(hello, ["id": "js-2", "result": ["version": 1]])
        let reserved = try await harness.send(#"{"id":"js-3","method":"slimbridge.foo"}"#, origin: Self.evil)
        XCTAssertEqual(reserved, Self.error("js-3", -32601, "Method not found: slimbridge.foo"))
        XCTAssertEqual(harness.kinds, [])
    }

    @MainActor
    func testRejectsInvalidAllowlists() async throws {
        let harness = try await connectedHarness()
        XCTAssertThrowsError(try harness.core.setAllowedOrigins(.anyOrigin, forModule: "Math")) { error in
            XCTAssertEqual(error as? BridgeRegistrationError, .invalidModule("Math"))
        }
        XCTAssertThrowsError(try harness.core.setAllowedOrigins(.anyOrigin, forModule: "math.add")) { error in
            XCTAssertEqual(error as? BridgeRegistrationError, .invalidModule("math.add"))
        }
        XCTAssertThrowsError(try harness.core.setAllowedOrigins(.anyOrigin, forModule: "slimbridge")) { error in
            XCTAssertEqual(error as? BridgeRegistrationError, .reservedName("slimbridge"))
        }
        // A failed call leaves the previous allowlist in place.
        XCTAssertThrowsError(try harness.core.setAllowedOrigins(.origins(["https://evil.example", "example.com"]), forModule: "math")) { error in
            XCTAssertEqual(error as? BridgeRegistrationError, .invalidOrigin("example.com"))
        }
        let allowed = try await harness.send(#"{"id":"js-1","method":"math.add","params":{"a":1,"b":2}}"#)
        XCTAssertEqual(allowed, ["id": "js-1", "result": 3])
        let denied = try await harness.send(#"{"id":"js-2","method":"math.add","params":{"a":1,"b":2}}"#, origin: Self.evil)
        XCTAssertEqual(denied, Self.error("js-2", -32000, "Origin not allowed: https://evil.example"))

        // A port that overflows is not read as the default port.
        XCTAssertThrowsError(try harness.core.setAllowedOrigins(.origins(["https://evil.example:99999999999999999999"]), forModule: "math")) { error in
            XCTAssertEqual(error as? BridgeRegistrationError, .invalidOrigin("https://evil.example:99999999999999999999"))
        }
        let stillAllowed = try await harness.send(#"{"id":"js-3","method":"math.add","params":{"a":1,"b":2}}"#)
        XCTAssertEqual(stillAllowed, ["id": "js-3", "result": 3])
        let stillDenied = try await harness.send(#"{"id":"js-4","method":"math.add","params":{"a":1,"b":2}}"#, origin: Self.evil)
        XCTAssertEqual(stillDenied, Self.error("js-4", -32000, "Origin not allowed: https://evil.example"))
    }

    @MainActor
    func testInternationalizedHostsMatchInTheirASCIIForm() async throws {
        let harness = try await connectedHarness()
        try harness.core.setAllowedOrigins(.origins(["https://xn--bcher-kva.example"]), forModule: "math")
        // WebKit reports the host in its ASCII form.
        let idn = WebOrigin(scheme: "https", host: "xn--bcher-kva.example", port: 0)
        let reply = try await harness.send(#"{"id":"js-1","method":"math.add","params":{"a":1,"b":2}}"#, origin: idn)
        XCTAssertEqual(reply, ["id": "js-1", "result": 3])
        XCTAssertEqual(harness.kinds, [])
    }

    // MARK: - Events and responses

    @MainActor
    func testEvents() async throws {
        let harness = Harness()
        // Before the handshake: reported, except slimbridge.*.
        let early = try await harness.send(#"{"event":"page.changed","data":null}"#)
        XCTAssertNil(early)
        let ready = try await harness.send(#"{"event":"slimbridge.ready"}"#)
        XCTAssertNil(ready)
        let reserved = try await harness.send(#"{"event":"slimbridge.other"}"#)
        XCTAssertNil(reserved)
        XCTAssertEqual(harness.kinds, [.receivedBeforeHandshake, .receivedBeforeHandshake])
        try await harness.connect()
        // After it: dropped silently, as events with no listener.
        let later = try await harness.send(#"{"event":"page.changed"}"#)
        XCTAssertNil(later)
        let laterReserved = try await harness.send(#"{"event":"slimbridge.other"}"#)
        XCTAssertNil(laterReserved)
        XCTAssertEqual(harness.kinds, [.receivedBeforeHandshake, .receivedBeforeHandshake])
        // Invalid events are reported.
        for text in [#"{"id":"x","event":"page.changed"}"#, #"{"event":"changed"}"#, #"{"event":1}"#, #"{"event":"a.b","result":1}"#] {
            let reply = try await harness.send(text)
            XCTAssertNil(reply, text)
        }
        XCTAssertEqual(harness.kinds.dropFirst(2), [.invalidMessage, .invalidMessage, .invalidMessage, .invalidMessage])
    }

    @MainActor
    func testResponsesAreNeverAnswered() async throws {
        let harness = try await connectedHarness()
        let valid = [
            #"{"id":"native-1","result":null}"#,
            #"{"id":"native-1","error":{"code":-32603,"message":"Internal error","data":{}}}"#,
            #"{"id":"native-1","error":{"code":-3.2603e4,"message":"Internal error"}}"#,
        ]
        for text in valid {
            let reply = try await harness.send(text)
            XCTAssertNil(reply, text)
        }
        XCTAssertEqual(harness.kinds, [.unknownResponse, .unknownResponse, .unknownResponse])
        let invalid = [
            #"{"id":null,"error":{"code":-32700,"message":"Parse error"}}"#,
            #"{"id":"js-1","result":1,"error":{"code":-32603,"message":"Internal error"}}"#,
            #"{"id":"js-1","error":{"code":1.5,"message":"x"}}"#,
            #"{"id":"js-1","error":{"code":2147483648,"message":"x"}}"#,
            #"{"id":"js-1","error":{"code":2.147483648e9,"message":"x"}}"#,
            #"{"id":"js-1","error":{"message":"x"}}"#,
            #"{"id":"js-1","error":{"code":1}}"#,
            #"{"id":"js-1","error":"x"}"#,
            #"{"id":"js-1"}"#,
            #"{}"#,
        ]
        for text in invalid {
            let reply = try await harness.send(text)
            XCTAssertNil(reply, text)
        }
        XCTAssertEqual(Array(harness.kinds.dropFirst(3)), Array(repeating: .invalidMessage, count: invalid.count))
    }

    // MARK: - Spec examples

    @MainActor
    func testEveryValidSpecRequestGetsExactlyOneResponse() async throws {
        let examples = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SlimBridgeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // apple
            .deletingLastPathComponent() // repository root
            .appendingPathComponent("spec/examples/valid")
        let files = try FileManager.default.contentsOfDirectory(atPath: examples.path)
            .filter { $0.hasPrefix("request-") && $0.hasSuffix(".json") }
            .sorted()
        XCTAssertFalse(files.isEmpty)
        let harness = try await connectedHarness()
        for file in files {
            let text = try String(contentsOf: examples.appendingPathComponent(file), encoding: .utf8)
            guard case .object(let request) = try JSONParser.parse(text) else { return XCTFail(file) }
            let reply = try await harness.send(text)
            guard case .object(let response)? = reply else { return XCTFail("\(file): no response") }
            XCTAssertEqual(response["id"], request["id"], file)
            XCTAssertEqual(response.keys.contains("result") || response.keys.contains("error"), true, file)
        }
    }
}
