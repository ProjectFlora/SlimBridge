import Foundation
import SlimBridgeMacros
import XCTest
@testable import SlimBridge

/// A module declared with the macros (issue #54), used by the behavior tests.
@SlimBridgeModule("sensormap")
struct BehaviorModule: SlimBridgeModule {
    struct AddParams: Codable, Sendable {
        var a: Int
        var b: Int
    }

    struct Info: Codable, Sendable {
        var name: String
    }

    struct Tick: Codable, Sendable {
        var count: Int
    }

    @SlimBridgeMethod
    static func add(_ params: AddParams) async throws -> Int {
        params.a + params.b
    }

    @SlimBridgeMethod
    static func info() async throws -> Info {
        Info(name: "n")
    }

    @SlimBridgeMethod
    static func ping() async throws {}

    @SlimBridgeEvent
    static func tick(_ data: Tick) {}

    @SlimBridgeEvent("appActive")
    static func appActive() {}
}

/// The macro-declared module behaves like one registered by hand: the same
/// calls produce the same responses (the acceptance criterion of issue #54),
/// and the generated emit helpers deliver the events.
final class MacroModuleTests: XCTestCase {
    private static let origin = WebOrigin(parsing: "https://example.com")

    @MainActor
    private func connectedBridge() async throws -> Bridge {
        let bridge = Bridge()
        try bridge.setAllowedOrigins(.origins(["https://example.com"]), forModule: "sensormap")
        try bridge.setDeliveryAllowedOrigins(.anyOrigin)
        let reply = await bridge.core.receive(
            #"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#,
            isMainFrame: true, origin: Self.origin)
        XCTAssertEqual(reply, #"{"id":"js-0","result":{"version":1}}"#)
        return bridge
    }

    @MainActor
    private func call(_ bridge: Bridge, _ text: String) async throws -> JSONValue? {
        guard let reply = await bridge.core.receive(text, isMainFrame: true, origin: Self.origin) else {
            return nil
        }
        return try JSONParser.parse(reply)
    }

    @MainActor
    func testAMacroModuleAnswersLikeAHandRegisteredOne() async throws {
        let bridge = try await connectedBridge()
        try BehaviorModule.register(on: bridge)

        // params + result
        let added = try await call(bridge, #"{"id":"1","method":"sensormap.add","params":{"a":2,"b":3}}"#)
        XCTAssertEqual(added, ["id": "1", "result": 5])
        // bad params: -32602 with the coding path
        let bad = try await call(bridge, #"{"id":"2","method":"sensormap.add","params":{"a":1}}"#)
        XCTAssertEqual(bad, ["id": "2", "error": ["code": -32602, "message": "Invalid params", "data": ["path": "b"]]])
        // no params + result
        let info = try await call(bridge, #"{"id":"3","method":"sensormap.info"}"#)
        XCTAssertEqual(info, ["id": "3", "result": ["name": "n"]])
        // void handler: null
        let ping = try await call(bridge, #"{"id":"4","method":"sensormap.ping"}"#)
        XCTAssertEqual(ping, ["id": "4", "result": .null])
    }

    @MainActor
    func testTheSameSurfaceAnswersIdenticallyByHandAndByMacro() async throws {
        // The acceptance criterion of issue #54: a module declared with the
        // macros passes the same tests as one registered by hand. The same
        // requests go to both bridges, and the answers must be identical.
        let macro = try await connectedBridge()
        try BehaviorModule.register(on: macro)

        let manual = Bridge()
        try manual.setAllowedOrigins(.origins(["https://example.com"]), forModule: "sensormap")
        try manual.setDeliveryAllowedOrigins(.anyOrigin)
        let hello = await manual.core.receive(
            #"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#,
            isMainFrame: true, origin: Self.origin)
        XCTAssertEqual(hello, #"{"id":"js-0","result":{"version":1}}"#)
        try manual.register("sensormap.add") { (params: BehaviorModule.AddParams) async throws -> Int in
            params.a + params.b
        }
        try manual.register("sensormap.ping") { () async throws in
        }

        let requests = [
            #"{"id":"1","method":"sensormap.add","params":{"a":2,"b":3}}"#,
            #"{"id":"2","method":"sensormap.add","params":{"a":1}}"#,
            #"{"id":"3","method":"sensormap.ping"}"#,
        ]
        for request in requests {
            let byMacro = await macro.core.receive(request, isMainFrame: true, origin: Self.origin)
            let byHand = await manual.core.receive(request, isMainFrame: true, origin: Self.origin)
            XCTAssertEqual(byMacro, byHand)
            XCTAssertNotNil(byMacro)
        }
    }

    @MainActor
    func testTheGeneratedEmitHelpersDeliverEvents() async throws {
        let bridge = try await connectedBridge()
        try BehaviorModule.register(on: bridge)
        // Record what the bridge delivers to the page, as the send tests do.
        @MainActor final class Transport {
            var delivered: [String] = []
            func install(into core: BridgeCore) {
                core.deliver = { [weak self] text, _, _, completion in
                    self?.delivered.append(text)
                    completion(true, nil)
                }
            }
        }
        let transport = Transport()
        transport.install(into: bridge.core)

        try BehaviorModule.emitTick(on: bridge, BehaviorModule.Tick(count: 7))
        try BehaviorModule.emitAppActive(on: bridge)

        XCTAssertEqual(transport.delivered.count, 2)
        let messages = try transport.delivered.map { try JSONParser.parse($0) }
        XCTAssertEqual(messages[0], ["event": "sensormap.tick", "data": ["count": 7]])
        // An event without a payload carries no `data` member at all.
        XCTAssertEqual(messages[1], ["event": "sensormap.appActive"])
    }
}