import Foundation
import XCTest
@_spi(Conformance) @testable import SlimBridge

/// The param checks and results of the native test API
/// (``ConformanceNative``), through `BridgeCore.receive`, without a web view.
final class ConformanceNativeTests: XCTestCase {
    private static let originText = "slimbridge-test://conformance"
    private static let origin = WebOrigin(parsing: originText)

    @MainActor
    private func makeBridge() async throws -> Bridge {
        let bridge = Bridge()
        try ConformanceNative.register(on: bridge, allowedOrigin: Self.originText)
        // No web view runs here, so no page origin is recorded: allow
        // delivery from any origin to exercise the test API itself.
        try bridge.setDeliveryAllowedOrigins(.anyOrigin)
        let hello = try await send(#"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#, to: bridge)
        XCTAssertEqual(hello, ["id": "js-0", "result": ["version": 1]])
        return bridge
    }

    @MainActor
    private func send(_ text: String, to bridge: Bridge, origin: WebOrigin? = ConformanceNativeTests.origin) async throws -> JSONValue? {
        guard let reply = await bridge.core.receive(text, isMainFrame: true, origin: origin) else { return nil }
        return try JSONParser.parse(reply)
    }

    /// Sends a request for `method` with `params` (JSON text) and returns the
    /// reply's `result` or `error` member.
    @MainActor
    private func call(_ method: String, _ params: String?, on bridge: Bridge) async throws -> (result: JSONValue?, error: JSONValue?) {
        let paramsMember = params.map { #","params":\#($0)"# } ?? ""
        let reply = try await send(#"{"id":"js-1","method":"\#(method)"\#(paramsMember)}"#, to: bridge)
        guard case .object(let members)? = reply else {
            XCTFail("No reply for \(method)")
            return (nil, nil)
        }
        return (members["result"], members["error"])
    }

    @MainActor
    private func assertInvalidParams(_ method: String, _ params: String?, on bridge: Bridge, file: StaticString = #filePath, line: UInt = #line) async throws {
        let reply = try await call(method, params, on: bridge)
        XCTAssertNil(reply.result, "\(method) \(params ?? "(none)") was answered with a result", file: file, line: line)
        guard case .object(let error)? = reply.error else {
            return XCTFail("\(method) \(params ?? "(none)") got no error", file: file, line: line)
        }
        XCTAssertEqual(error["code"], .number("-32602"), "\(method) \(params ?? "(none)")", file: file, line: line)
    }

    // MARK: - Origin

    @MainActor
    func testOtherOriginsAreRefused() async throws {
        let bridge = try await makeBridge()
        let reply = try await send(#"{"id":"js-1","method":"conformance.echo"}"#, to: bridge, origin: WebOrigin(parsing: "https://example.com"))
        guard case .object(let members)? = reply, case .object(let error)? = members["error"] else {
            return XCTFail("No error response: \(String(describing: reply))")
        }
        XCTAssertEqual(error["code"], .number("-32000"))
    }

    // MARK: - echo

    @MainActor
    func testEchoReturnsParamsUnchanged() async throws {
        let bridge = try await makeBridge()
        let params = #"{"a":1.50,"b":null,"c":"x\ny","d":[true,{"e":-0}]}"#
        let reply = try await call("conformance.echo", params, on: bridge)
        XCTAssertEqual(reply.result, try JSONParser.parse(params))
        XCTAssertEqual(reply.result?.jsonText, #"{"a":1.50,"b":null,"c":"x\ny","d":[true,{"e":-0}]}"#)
    }

    @MainActor
    func testEchoWithoutParamsReturnsEmptyObject() async throws {
        let bridge = try await makeBridge()
        let reply = try await call("conformance.echo", nil, on: bridge)
        XCTAssertEqual(reply.result, .object([:]))
    }

    // MARK: - fail

    @MainActor
    func testFailAnswersWithTheGivenError() async throws {
        let bridge = try await makeBridge()
        let withData = try await call("conformance.fail", #"{"code":1001,"message":"boom","data":{"k":[1]}}"#, on: bridge)
        XCTAssertEqual(withData.error, ["code": 1001, "message": "boom", "data": ["k": [1]]])
        let nullData = try await call("conformance.fail", #"{"code":-32601,"message":"m","data":null}"#, on: bridge)
        XCTAssertEqual(nullData.error, ["code": -32601, "message": "m", "data": .null])
        let noData = try await call("conformance.fail", #"{"code":1.0,"message":"m"}"#, on: bridge)
        XCTAssertEqual(noData.error, ["code": 1, "message": "m"])
    }

    @MainActor
    func testFailChecksItsParams() async throws {
        let bridge = try await makeBridge()
        for params in [
            nil,
            #"{"message":"m"}"#,
            #"{"code":"1","message":"m"}"#,
            #"{"code":1.5,"message":"m"}"#,
            #"{"code":2147483648,"message":"m"}"#,
            #"{"code":1}"#,
            #"{"code":1,"message":2}"#,
            #"{"code":1,"message":"m","extra":true}"#,
        ] {
            try await assertInvalidParams("conformance.fail", params, on: bridge)
        }
    }

    // MARK: - emit

    @MainActor
    func testEmitAnswersNull() async throws {
        let bridge = try await makeBridge()
        let delivered = Delivered()
        bridge.core.deliver = { text, _, _, completion in
            delivered.texts.append(text)
            completion(true, nil)
        }
        let reply = try await call("conformance.emit", #"{"event":"page.tick","data":null}"#, on: bridge)
        XCTAssertEqual(reply.result, .null)
        let noData = try await call("conformance.emit", #"{"event":"page.tick"}"#, on: bridge)
        XCTAssertEqual(noData.result, .null)
        // Each event was handed to the transport before its response returned.
        XCTAssertEqual(try delivered.texts.map { try JSONParser.parse($0) }, [
            ["event": "page.tick", "data": .null],
            ["event": "page.tick"],
        ])
    }

    @MainActor
    func testEmitChecksItsParams() async throws {
        let bridge = try await makeBridge()
        for params in [
            nil,
            #"{"event":1}"#,
            #"{"event":"no-dot"}"#,
            #"{"event":"slimbridge.ready"}"#,
            #"{"event":"page.tick","extra":1}"#,
        ] {
            try await assertInvalidParams("conformance.emit", params, on: bridge)
        }
    }

    // MARK: - callJs

    @MainActor
    func testCallJsReturnsTheCallsFailureAsItsResult() async throws {
        // Without a web view the request is not delivered: the adapter
        // settles the call with -32004, which comes back as the result.
        let bridge = try await makeBridge()
        let reply = try await call("conformance.callJs", #"{"method":"page.add","params":{"a":1},"timeoutMs":100}"#, on: bridge)
        XCTAssertNil(reply.error)
        guard case .object(let result)? = reply.result, case .object(let error)? = result["error"] else {
            return XCTFail("No error result: \(String(describing: reply.result))")
        }
        XCTAssertEqual(Set(result.keys), ["error"])
        XCTAssertEqual(error["code"], .number("-32004"))
        guard case .string(_)? = error["message"] else { return XCTFail("No message: \(error)") }
    }

    @MainActor
    func testCallJsReturnsThePagesResult() async throws {
        let bridge = try await makeBridge()
        let requests = Delivered()
        bridge.core.deliver = { text, _, _, completion in
            requests.texts.append(text)
            completion(true, nil)
        }
        let origin = Self.origin
        let task = Task { @MainActor () async throws -> String? in
            await bridge.core.receive(
                #"{"id":"js-1","method":"conformance.callJs","params":{"method":"page.add","params":{"a":1}}}"#,
                isMainFrame: true, origin: origin)
        }
        let clock = ContinuousClock()
        let limit = clock.now.advanced(by: .seconds(5))
        while requests.texts.isEmpty {
            guard clock.now < limit else { return XCTFail("callJs sent no request") }
            await Task.yield()
        }
        guard case .object(let request) = try JSONParser.parse(requests.texts[0]), case .string(let id)? = request["id"] else {
            return XCTFail("Not a request: \(requests.texts[0])")
        }
        XCTAssertEqual(request["method"], "page.add")
        XCTAssertEqual(request["params"], ["a": 1])
        let none = try await send(#"{"id":\#(JSONValue.quoted(id)),"result":{"sum":3}}"#, to: bridge)
        XCTAssertNil(none)
        let reply = try await awaitSettled(task, "callJs settles after the page's response")
        XCTAssertEqual(try reply.map { try JSONParser.parse($0) }, ["id": "js-1", "result": ["result": ["sum": 3]]])
    }

    @MainActor
    func testCallJsChecksItsParams() async throws {
        let bridge = try await makeBridge()
        for params in [
            nil,
            #"{"method":"nodot"}"#,
            #"{"method":"page.add","params":[1]}"#,
            #"{"method":"page.add","params":null}"#,
            #"{"method":"page.add","timeoutMs":0}"#,
            #"{"method":"page.add","timeoutMs":-1}"#,
            #"{"method":"page.add","timeoutMs":1.5}"#,
            #"{"method":"page.add","timeoutMs":"5"}"#,
            #"{"method":"page.add","extra":1}"#,
            #"{"method":"slimbridge.hello"}"#,
        ] {
            try await assertInvalidParams("conformance.callJs", params, on: bridge)
        }
    }

    // MARK: - slowReply

    @MainActor
    func testSlowReplyAnswersAfterTheDelay() async throws {
        let bridge = try await makeBridge()
        let clock = ContinuousClock()
        let start = clock.now
        let reply = try await call("conformance.slowReply", #"{"delayMs":50,"result":{"r":1}}"#, on: bridge)
        XCTAssertGreaterThanOrEqual(clock.now - start, .milliseconds(50))
        XCTAssertEqual(reply.result, ["r": 1])
        let noResult = try await call("conformance.slowReply", #"{"delayMs":0}"#, on: bridge)
        XCTAssertEqual(noResult.result, .null)
    }

    @MainActor
    func testSlowReplyChecksItsParams() async throws {
        let bridge = try await makeBridge()
        for params in [nil, #"{"delayMs":-1}"#, #"{"delayMs":"1"}"#, #"{"delayMs":1,"extra":1}"#] {
            try await assertInvalidParams("conformance.slowReply", params, on: bridge)
        }
    }

    // MARK: - Unregistered methods

    @MainActor
    func testOtherMethodsAreNotFound() async throws {
        let bridge = try await makeBridge()
        for method in ["conformance.events", "conformance.unknown"] {
            let reply = try await call(method, nil, on: bridge)
            guard case .object(let error)? = reply.error else { return XCTFail("\(method) got no error") }
            XCTAssertEqual(error["code"], .number("-32601"), method)
        }
    }
}

/// Texts the stubbed delivery received, in order.
@MainActor
private final class Delivered {
    var texts: [String] = []
}
