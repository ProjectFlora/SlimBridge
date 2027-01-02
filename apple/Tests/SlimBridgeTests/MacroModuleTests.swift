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

/// A module whose method names are the names the generated code binds
/// locally: `bridge`, the parameter of `register(on:)`, and `params`, the
/// parameter of the generated closure. The generated calls are qualified
/// with `Self.`, so they still resolve to the static functions. This module
/// is also the compiled fixture Orca Bot asked for: it only builds if the
/// generated code compiles.
@SlimBridgeModule("collide")
struct CollisionModule: SlimBridgeModule {
    struct P: Codable, Sendable {
        var n: Int
    }

    @SlimBridgeMethod
    static func bridge(_ params: P) async throws -> Int {
        params.n
    }

    @SlimBridgeMethod("params")
    static func params(_ params: P) async throws -> Int {
        params.n * 2
    }
}

/// A module whose record renames its wire keys with an explicit `CodingKeys`:
/// the generated definition must name the keys the synthesized Codable reads
/// and writes, and a property no case names takes no part in the wire format.
@SlimBridgeModule("keymap")
struct KeyMapModule: SlimBridgeModule {
    struct Summary: Codable, Sendable {
        var count: Int
        var note: String?
        var hidden: Int = 0

        enum CodingKeys: String, CodingKey {
            case count = "total"
            case note
        }
    }

    @SlimBridgeMethod
    static func summary(_ params: Summary) async throws -> Int {
        params.count
    }
}

/// A module whose nested record shadows a scalar type name: inside the module
/// `Int` resolves to `ShadowModule.Int`, so the definition file must describe
/// that record as the params object, not the integer scalar the name matches.
@SlimBridgeModule("shadow")
struct ShadowModule: SlimBridgeModule {
    struct Int: Codable, Sendable {
        var flag: Bool
    }

    @SlimBridgeMethod
    static func check(_ params: Int) async throws -> Bool {
        params.flag
    }
}

/// A module whose records mix ordinary stored members with lazy properties:
/// the lazy ones take no part in the synthesized Codable, so the definition
/// file omits them and the wire agrees. The compiled module is the fixture:
/// it only builds if the generated code compiles.
@SlimBridgeModule("lazywire")
struct LazyWireModule: SlimBridgeModule {
    struct Report: Codable, Sendable {
        var count: Int
        var observed: Int = 7 {
            willSet { }
        }
        lazy var cached: Int = 0
    }

    struct EchoParams: Codable, Sendable {
        var n: Int
        lazy var memo: Int = 0
    }

    @SlimBridgeMethod
    static func report() async throws -> Report {
        var report = Report(count: 3)
        report.cached = 99
        return report
    }

    @SlimBridgeMethod
    static func echo(_ params: EchoParams) async throws -> Int {
        params.n
    }
}

/// A module whose String enum escapes a case name with backticks: Swift's
/// synthesized raw value is the bare identifier, so the definition must name
/// the value the encoder actually writes. The test compares the definition
/// with the encoded values — the compiled fixture is the point: the module
/// only builds if the generated code compiles.
@SlimBridgeModule("escaped")
struct EscapedModule: SlimBridgeModule {
    enum Mode: String, Codable {
        case `default`
        case custom = "custom-value"
    }

    struct Payload: Codable, Sendable {
        var mode: Mode
    }

    @SlimBridgeMethod
    static func describe(_ params: Payload) async throws -> Payload {
        params
    }
}

/// A module whose annotated method has an unannotated async counterpart, and
/// whose annotated labeled method has an unannotated same-type overload
/// under a different label: the generated call binds the compound name to
/// the annotated declaration's function type, so the bridge answers with the
/// synchronous, labeled handler. The compiled fixture is the point: it only
/// builds if the binding selects the annotated overload (a bare reference is
/// ambiguous among the label overloads), and the wire answers prove which
/// handlers ran.
@SlimBridgeModule("overload")
struct OverloadModule: SlimBridgeModule {
    struct EchoParams: Codable, Sendable {
        var n: Int
    }

    @SlimBridgeMethod
    static func echo(_ params: EchoParams) -> Int {
        params.n
    }

    static func echo(_ params: EchoParams) async -> Int {
        params.n * 100
    }

    @SlimBridgeMethod
    static func shout(input params: EchoParams) -> Int {
        params.n * 1000
    }

    static func shout(other params: EchoParams) -> Int {
        params.n
    }
}

/// A module whose annotated method is variadic: the bridge decodes exactly
/// one params record and the handler forwards it as the single variadic
/// element, and the generated binding types the function value as the
/// variadic function type. The compiled fixture is the point: the module
/// only builds if the binding carries the variadic marker, and the wire
/// answer proves the handler received one element.
@SlimBridgeModule("variadic")
struct VariadicModule: SlimBridgeModule {
    struct CountParams: Codable, Sendable {
        var n: Int
    }

    @SlimBridgeMethod
    static func count(_ values: CountParams...) -> Int {
        values.reduce(0) { $0 + $1.n }
    }
}

/// A module whose annotated method is an ordinary synchronous `@MainActor`
/// function: the generated binding preserves the actor qualifier in the
/// function type — the unqualified synchronous type loses the isolation and
/// Swift 6 rejects the conversion — and awaits the isolating call from the
/// bridge's async closure. The compiled fixture is the point: the module
/// only builds if the binding carries the qualifier, and the handler returns
/// its answer only from the main thread, so the wire assertion proves the
/// isolating call ran there.
@SlimBridgeModule("actormod")
struct ActorModule: SlimBridgeModule {
    struct EchoParams: Codable, Sendable {
        var n: Int
    }

    @MainActor
    @SlimBridgeMethod
    static func echo(_ params: EchoParams) -> Int {
        Thread.isMainThread ? params.n : -1
    }
}

/// A module declaring the identity check's former name as one of its own
/// bridge methods while exposing bare scalars: the generated checks are
/// statements inside `register(on:)` and introduce no member of their own, so
/// a module may declare any name its own code uses. The compiled fixture is
/// the point: the module only builds if the generated code collides with
/// nothing.
@SlimBridgeModule("collidecheck")
struct ScalarNameCollisionModule: SlimBridgeModule {
    struct EchoParams: Codable, Sendable {
        var n: Int
    }

    @SlimBridgeMethod
    static func verifyScalarSpelling() -> Int { 1 }

    @SlimBridgeMethod
    static func read(_ params: EchoParams) -> Int { params.n }
}

/// A module whose type carries `@MainActor`: its synchronous method inherits
/// the isolation, and the generated binding preserves the qualifier while
/// the metadata witnesses are `nonisolated` to satisfy the protocol's
/// non-isolated requirements. `ping` exercises the `nonisolated` override:
/// its method is not isolated, and its binding stays plain. The compiled
/// fixture is the point: the module only builds if both hold, and the
/// inherited handler answers only from the main thread, so the wire
/// assertion proves the isolating call ran there.
@MainActor
@SlimBridgeModule("mainmod")
struct MainActorModule: SlimBridgeModule {
    struct EchoParams: Codable, Sendable {
        var n: Int
    }

    @SlimBridgeMethod
    static func echo(_ params: EchoParams) -> Int {
        Thread.isMainThread ? params.n : -1
    }

    @SlimBridgeMethod
    nonisolated static func ping() {}
}

/// A file-scope `private` module: declarations elsewhere in the file can name
/// the type, but its `private` members are not accessible to them, so the
/// generated helpers carry `fileprivate`. The fixture only builds — and the
/// same-file caller below only compiles — if the helpers are reachable.
@SlimBridgeModule("privatemod")
private struct PrivateModule: SlimBridgeModule {
    struct Params: Codable, Sendable {
        var n: Int
    }

    @SlimBridgeMethod
    static func double(_ params: Params) async throws -> Int {
        params.n * 2
    }

    @SlimBridgeEvent("ping")
    static func ping() {}
}

/// A module whose event payload is `private`: the generated emit helper
/// exposes the payload in its signature, so Swift bounds the helper's access
/// to the payload's (`private`), narrower than the module's own access gives
/// the other helpers. The payload reference is written escaped (`` `Tick` ``):
/// the access lookup compares the bare names, so the escaped spelling still
/// bounds the helper. The compiled fixture is the point: the module only
/// builds if the helper's access is legal, and `emitTickFromInside` only
/// compiles if the private helper is reachable from inside the module — the
/// only scope that can name the private payload.
@SlimBridgeModule("privatetick")
private struct PrivateTickModule: SlimBridgeModule {
    private struct Tick: Codable, Sendable {
        var count: Int
    }

    @SlimBridgeEvent("tick")
    private static func tick(_ data: `Tick`) {}

    @MainActor
    static func emitTickFromInside(on bridge: Bridge) throws {
        try emitTick(on: bridge, Tick(count: 7))
    }
}

/// A module whose handler throws a `BridgeError`: the parity test compares how
/// the thrown error reaches the page on both bridges, which the successful
/// calls alone cannot show.
@SlimBridgeModule("boom")
struct ThrowModule: SlimBridgeModule {
    struct RunParams: Codable, Sendable {
        var fail: Bool
    }

    @SlimBridgeMethod
    static func run(_ params: RunParams) async throws -> Int {
        if params.fail {
            throw BridgeError(code: 7, message: "Failed on purpose", data: ["reason": "test"])
        }
        return 1
    }
}

/// A module whose method result is a nested record named `Void`: inside the
/// module the name resolves to the record, not to the standard library's
/// Void, so the method has a result and the definition describes it. The
/// compiled fixture is the point: the generated registration only builds if
/// the result type resolves to the record.
@SlimBridgeModule("voidmod")
struct VoidModule: SlimBridgeModule {
    struct Void: Codable, Sendable {
        var flag: Bool
    }

    @SlimBridgeMethod
    static func check() async throws -> Void {
        Void(flag: true)
    }
}

/// A module whose record escapes the `CodingKeys` name with backticks: the
/// enum synthesis reads is declared as `` enum `CodingKeys` ``, and the
/// definition must name the renamed wire key exactly as the bare-name
/// KeyMapModule does. The compiled fixture is the point: the wire test only
/// passes if the lookup normalizes the declaration.
@SlimBridgeModule("escapedkeys")
struct EscapedKeysModule: SlimBridgeModule {
    struct Summary: Codable, Sendable {
        var count: Int
        var note: String?

        enum `CodingKeys`: String, CodingKey {
            case count = "total"
            case note
        }
    }

    @SlimBridgeMethod
    static func summary(_ params: Summary) async throws -> Int {
        params.count
    }
}

/// A module whose nested records are named `Bridge`, `JSONValue`, and
/// `String`: the generated registration, emit helper, and witnesses
/// reference the runtime types, so they qualify them — the nested records
/// would shadow the unqualified names inside the module. The compiled
/// fixture is the point: the generated code only builds if the references
/// resolve to the library types, and the `String`-named record still
/// answers as a result.
@SlimBridgeModule("shadows")
struct ShadowRuntimeModule: SlimBridgeModule {
    struct Bridge: Codable, Sendable {
        var n: Int
    }

    struct JSONValue: Codable, Sendable {
        var flag: Bool
    }

    struct String: Codable, Sendable {
        var count: Int
    }

    struct EchoParams: Codable, Sendable {
        var n: Int
    }

    struct PingPayload: Codable, Sendable {
        var flag: Bool
    }

    @SlimBridgeMethod
    static func echo(_ params: EchoParams) async throws -> Int {
        params.n
    }

    @SlimBridgeMethod
    static func count() async throws -> String {
        String(count: 3)
    }

    @SlimBridgeEvent("ping")
    static func ping(_ data: PingPayload) {}
}

/// The same-file caller of the access fixture: it can name the private type,
/// so it must be able to call both generated helpers.
@MainActor
private func registerPrivateModule(on bridge: Bridge) throws {
    try PrivateModule.register(on: bridge)
    try PrivateModule.emitPing(on: bridge)
}

/// The macro-declared module behaves like one registered by hand: the same
/// calls produce the same responses (the acceptance criterion of issue #54),
/// and the generated emit helpers deliver the events.
final class MacroModuleTests: XCTestCase {
    private static let origin = WebOrigin(parsing: "https://example.com")

    @MainActor
    private func connectedBridge() async throws -> Bridge {
        try await connectedBridge(forModules: ["sensormap"])
    }

    @MainActor
    private func connectedBridge(forModules modules: [String]) async throws -> Bridge {
        let bridge = Bridge()
        for module in modules {
            try bridge.setAllowedOrigins(.origins(["https://example.com"]), forModule: module)
        }
        try bridge.setDeliveryAllowedOrigins(.anyOrigin)
        let reply = await bridge.core.receive(
            #"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#,
            isMainFrame: true, origin: Self.origin)
        XCTAssertEqual(reply, #"{"id":"js-0","result":{"version":1}}"#)
        // There is no page to answer the ping of the connection check, but
        // an event from the page confirms it too (spec §13.4).
        _ = await bridge.core.receive(#"{"event":"page.opened"}"#, isMainFrame: true, origin: Self.origin)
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
        // requests go to both bridges, and the answers must be identical —
        // and must be the expected ones: a change both bridges share together
        // still has to fail the test. The requests cover a successful call, a
        // missing field, a field of the wrong type, a void call, a
        // no-argument call that carries params, and a handler that throws a
        // `BridgeError` (the error has to reach the page with its code,
        // message, and data on both bridges).
        let macro = try await connectedBridge(forModules: ["sensormap", "boom"])
        try BehaviorModule.register(on: macro)
        try ThrowModule.register(on: macro)

        let manual = Bridge()
        for module in ["sensormap", "boom"] {
            try manual.setAllowedOrigins(.origins(["https://example.com"]), forModule: module)
        }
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
        try manual.register("boom.run") { (params: ThrowModule.RunParams) async throws -> Int in
            if params.fail {
                throw BridgeError(code: 7, message: "Failed on purpose", data: ["reason": "test"])
            }
            return 1
        }

        let requests: [(request: String, expected: JSONValue)] = [
            (#"{"id":"1","method":"sensormap.add","params":{"a":2,"b":3}}"#,
             ["id": "1", "result": 5]),
            (#"{"id":"2","method":"sensormap.add","params":{"a":1}}"#,
             ["id": "2", "error": ["code": -32602, "message": "Invalid params", "data": ["path": "b"]]]),
            (#"{"id":"3","method":"sensormap.ping"}"#,
             ["id": "3", "result": .null]),
            (#"{"id":"4","method":"sensormap.add","params":{"a":"x","b":3}}"#,
             ["id": "4", "error": ["code": -32602, "message": "Invalid params", "data": ["path": "a"]]]),
            (#"{"id":"5","method":"sensormap.ping","params":{"extra":1}}"#,
             ["id": "5", "result": .null]),
            (#"{"id":"6","method":"boom.run","params":{"fail":true}}"#,
             ["id": "6", "error": ["code": 7, "message": "Failed on purpose", "data": ["reason": "test"]]]),
            (#"{"id":"7","method":"boom.run","params":{"fail":false}}"#,
             ["id": "7", "result": 1]),
        ]
        for entry in requests {
            let byMacro = await macro.core.receive(entry.request, isMainFrame: true, origin: Self.origin)
            let byHand = await manual.core.receive(entry.request, isMainFrame: true, origin: Self.origin)
            XCTAssertEqual(byMacro, byHand)
            guard let byMacro else {
                XCTFail("no answer to \(entry.request)")
                continue
            }
            XCTAssertEqual(try JSONParser.parse(byMacro), entry.expected)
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

    @MainActor
    func testMethodNamesThatCollideWithTheGeneratedLocalsStillResolve() async throws {
        // The compiled fixture is the point: CollisionModule only builds if
        // the generated `Self.`-qualified calls resolve. These assertions
        // check the handlers really run.
        let bridge = try await connectedBridge(forModules: ["collide"])
        try CollisionModule.register(on: bridge)

        let viaBridge = try await call(bridge, #"{"id":"1","method":"collide.bridge","params":{"n":2}}"#)
        XCTAssertEqual(viaBridge, ["id": "1", "result": 2])
        let viaParams = try await call(bridge, #"{"id":"2","method":"collide.params","params":{"n":3}}"#)
        XCTAssertEqual(viaParams, ["id": "2", "result": 6])
    }

    @MainActor
    func testTheDefinitionNamesTheRenamedCodingKeysAndTheWireAgrees() async throws {
        // The definition file names the keys the synthesized Codable reads
        // and writes: `total`, not the property name `count`; the optional
        // member keeps its key; the property a case does not name is absent.
        XCTAssertEqual(
            KeyMapModule.methodDefinitionJSON,
            ##"{"format":1,"module":"keymap","methods":{"summary":{"params":{"$ref":"#/$defs/Summary"},"result":{"type":"integer"}}},"events":{},"$defs":{"Summary":{"type":"object","properties":{"total":{"type":"integer"},"note":{"type":"string"}},"required":["total"]}}}"##)

        let bridge = try await connectedBridge(forModules: ["keymap"])
        try KeyMapModule.register(on: bridge)

        // The renamed key decodes, exactly as the definition advertises.
        let renamed = try await call(bridge, #"{"id":"1","method":"keymap.summary","params":{"total":2,"note":"x"}}"#)
        XCTAssertEqual(renamed, ["id": "1", "result": 2])
        // The property name is not a key: -32602 at the missing renamed key.
        let property = try await call(bridge, #"{"id":"2","method":"keymap.summary","params":{"count":2}}"#)
        XCTAssertEqual(property, ["id": "2", "error": ["code": -32602, "message": "Invalid params", "data": ["path": "total"]]])
    }

    @MainActor
    func testAnEscapedCodingKeysEnumNameRenamesTheWireKey() async throws {
        // `` enum `CodingKeys` `` declares the enum synthesis reads: the
        // definition names the renamed key like the bare-name fixture, and
        // the wire agrees — the compiled fixture only passes if the lookup
        // normalizes the declaration.
        XCTAssertEqual(
            EscapedKeysModule.methodDefinitionJSON,
            ##"{"format":1,"module":"escapedkeys","methods":{"summary":{"params":{"$ref":"#/$defs/Summary"},"result":{"type":"integer"}}},"events":{},"$defs":{"Summary":{"type":"object","properties":{"total":{"type":"integer"},"note":{"type":"string"}},"required":["total"]}}}"##)

        let bridge = try await connectedBridge(forModules: ["escapedkeys"])
        try EscapedKeysModule.register(on: bridge)

        let renamed = try await call(bridge, #"{"id":"1","method":"escapedkeys.summary","params":{"total":2,"note":"x"}}"#)
        XCTAssertEqual(renamed, ["id": "1", "result": 2])
        let property = try await call(bridge, #"{"id":"2","method":"escapedkeys.summary","params":{"count":2}}"#)
        XCTAssertEqual(property, ["id": "2", "error": ["code": -32602, "message": "Invalid params", "data": ["path": "total"]]])
    }

    @MainActor
    func testNestedRecordsNamedBridgeAndJSONValueDoNotShadowTheRuntimeTypes() async throws {
        // The compiled fixture is the point: ShadowRuntimeModule declares
        // nested records named Bridge, JSONValue, and String, and the
        // generated registration, emit helper, and witnesses only build if
        // their runtime-type references are qualified. The assertions check
        // the handlers, the String-named result, and the helper really run.
        let bridge = try await connectedBridge(forModules: ["shadows"])
        try ShadowRuntimeModule.register(on: bridge)
        let echoed = try await call(bridge, #"{"id":"1","method":"shadows.echo","params":{"n":2}}"#)
        XCTAssertEqual(echoed, ["id": "1", "result": 2])
        // The nested record named String answers as a result: inside the
        // module the name resolves to the record, and the generated
        // witnesses (moduleName, methodDefinitionJSON, the rollback array)
        // keep the standard library's String.
        let counted = try await call(bridge, #"{"id":"2","method":"shadows.count"}"#)
        XCTAssertEqual(counted, ["id": "2", "result": ["count": 3]])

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

        try ShadowRuntimeModule.emitPing(on: bridge, ShadowRuntimeModule.PingPayload(flag: true))

        let delivered = try transport.delivered.map { try JSONParser.parse($0) }
        XCTAssertEqual(delivered, [["event": "shadows.ping", "data": ["flag": true]]])
    }

    @MainActor
    func testABridgeCallReturnsTheSynchronousHandlerWithAnAsyncCounterpart() async throws {
        // The compiled fixture is the point: OverloadModule declares an
        // annotated synchronous handler and an unannotated async counterpart,
        // and the module only builds if the generated call binds to the
        // annotated overload (Swift prefers the async one in the closure
        // otherwise). The answer proves the synchronous handler ran: 2, not
        // the counterpart's 200.
        let bridge = try await connectedBridge(forModules: ["overload"])
        try OverloadModule.register(on: bridge)
        let result = try await call(bridge, #"{"id":"1","method":"overload.echo","params":{"n":2}}"#)
        XCTAssertEqual(result, ["id": "1", "result": 2])
    }

    @MainActor
    func testALabeledBindingPicksTheAnnotatedOverload() async throws {
        // The compiled fixture is the point: OverloadModule declares an
        // annotated `shout(input:)` and an unannotated same-type
        // `shout(other:)` — a bare reference would be ambiguous between the
        // two — and the generated call binds the compound name and calls the
        // function value without labels. The answer proves the annotated
        // handler responded: 2000, not the other overload's 2.
        let bridge = try await connectedBridge(forModules: ["overload"])
        try OverloadModule.register(on: bridge)
        let result = try await call(bridge, #"{"id":"1","method":"overload.shout","params":{"n":2}}"#)
        XCTAssertEqual(result, ["id": "1", "result": 2000])
    }

    @MainActor
    func testAVariadicHandlerReceivesTheOneDecodedRecord() async throws {
        // The compiled fixture is the point: VariadicModule only builds if
        // the generated binding types the function value as the variadic
        // type, and the answer proves the handler received the one decoded
        // record — the sum over a single element, 2, not the 0 of none.
        let bridge = try await connectedBridge(forModules: ["variadic"])
        try VariadicModule.register(on: bridge)
        let result = try await call(bridge, #"{"id":"1","method":"variadic.count","params":{"n":2}}"#)
        XCTAssertEqual(result, ["id": "1", "result": 2])
    }

    @MainActor
    func testASynchronousMainActorHandlerRunsOnTheMainThread() async throws {
        // The compiled fixture is the point: ActorModule's handler is a
        // synchronous @MainActor function, and the module only builds if the
        // generated binding preserves the actor qualifier in the function
        // type and awaits the isolating call from the async closure. The
        // handler returns its answer only from the main thread, so the wire
        // answer (2, not -1) proves the call ran there.
        let bridge = try await connectedBridge(forModules: ["actormod"])
        try ActorModule.register(on: bridge)
        let result = try await call(bridge, #"{"id":"1","method":"actormod.echo","params":{"n":2}}"#)
        XCTAssertEqual(result, ["id": "1", "result": 2])
    }

    @MainActor
    func testAModuleMayDeclareTheCheckNameWhileExposingBareScalars() async throws {
        // The compiled fixture is the point: ScalarNameCollisionModule
        // declares `verifyScalarSpelling` as a bridge method while exposing
        // bare scalars — the generated identity checks are statements inside
        // register(on:), introducing no member of their own, so nothing
        // collides. The assertions check both handlers really run.
        let bridge = try await connectedBridge(forModules: ["collidecheck"])
        try ScalarNameCollisionModule.register(on: bridge)
        let named = try await call(bridge, #"{"id":"1","method":"collidecheck.verifyScalarSpelling"}"#)
        XCTAssertEqual(named, ["id": "1", "result": 1])
        let read = try await call(bridge, #"{"id":"2","method":"collidecheck.read","params":{"n":2}}"#)
        XCTAssertEqual(read, ["id": "2", "result": 2])
    }

    @MainActor
    func testAModuleTypeMainActorInheritsIsolationIntoTheHandler() async throws {
        // The compiled fixture is the point: MainActorModule's type carries
        // @MainActor, and the module only builds if the generated binding
        // preserves the inherited isolation in the function type and the
        // metadata witnesses are nonisolated for the protocol's
        // non-isolated requirements. The inherited handler answers only from
        // the main thread, so the wire answer (2, not -1) proves the
        // isolating call ran there; the nonisolated override answers as a
        // plain method.
        let bridge = try await connectedBridge(forModules: ["mainmod"])
        try MainActorModule.register(on: bridge)
        let echoed = try await call(bridge, #"{"id":"1","method":"mainmod.echo","params":{"n":2}}"#)
        XCTAssertEqual(echoed, ["id": "1", "result": 2])
        let pinged = try await call(bridge, #"{"id":"2","method":"mainmod.ping"}"#)
        XCTAssertEqual(pinged, ["id": "2", "result": .null])
    }

    @MainActor
    func testANestedRecordShadowingAScalarNameIsTheParamsObject() async throws {
        // Inside the module `Int` resolves to the nested record, so the
        // definition describes it as the params object (protocol §4) instead
        // of the integer scalar the name matches, and the generated handler
        // decodes the object the definition advertises.
        XCTAssertEqual(
            ShadowModule.methodDefinitionJSON,
            ##"{"format":1,"module":"shadow","methods":{"check":{"params":{"$ref":"#/$defs/Int"},"result":{"type":"boolean"}}},"events":{},"$defs":{"Int":{"type":"object","properties":{"flag":{"type":"boolean"}},"required":["flag"]}}}"##)

        let bridge = try await connectedBridge(forModules: ["shadow"])
        try ShadowModule.register(on: bridge)
        let ok = try await call(bridge, #"{"id":"1","method":"shadow.check","params":{"flag":true}}"#)
        XCTAssertEqual(ok, ["id": "1", "result": true])
    }

    @MainActor
    func testAConflictingRegistrationRollsBackAndTheRetrySucceeds() async throws {
        // A conflict on the module's last method: the registration throws
        // partway through, the handlers it installed before the conflict are
        // removed again, and the pre-existing handler for the conflicted name
        // keeps answering. Once the conflict is cleared, the retry registers
        // the whole module.
        let bridge = try await connectedBridge(forModules: ["sensormap"])
        try bridge.register("sensormap.ping") { () async throws in }

        XCTAssertThrowsError(try BehaviorModule.register(on: bridge))

        // The rolled-back handler is gone: -32601, not the module's answer.
        let add = try await call(bridge, #"{"id":"1","method":"sensormap.add","params":{"a":2,"b":3}}"#)
        XCTAssertEqual(add, ["id": "1", "error": ["code": -32601, "message": "Method not found: sensormap.add"]])
        // The pre-existing handler still answers.
        let ping = try await call(bridge, #"{"id":"2","method":"sensormap.ping"}"#)
        XCTAssertEqual(ping, ["id": "2", "result": .null])

        // The conflict is cleared: the retry succeeds and the module is whole.
        XCTAssertTrue(bridge.unregister("sensormap.ping"))
        try BehaviorModule.register(on: bridge)
        let added = try await call(bridge, #"{"id":"3","method":"sensormap.add","params":{"a":2,"b":3}}"#)
        XCTAssertEqual(added, ["id": "3", "result": 5])
    }

    @MainActor
    func testTheDefinitionOmitsLazyMembersAndTheWireAgrees() async throws {
        // The lazy members take no part in the synthesized Codable: the
        // definition omits them, and the actual wire agrees with it. The
        // observer-backed member is an ordinary stored member and is encoded
        // with its value; the reply's keys are exactly the definition's
        // properties, and the params decode ignores the lazy member's key.
        XCTAssertEqual(
            LazyWireModule.methodDefinitionJSON,
            ##"{"format":1,"module":"lazywire","methods":{"report":{"result":{"$ref":"#/$defs/Report"}},"echo":{"params":{"$ref":"#/$defs/EchoParams"},"result":{"type":"integer"}}},"events":{},"$defs":{"Report":{"type":"object","properties":{"count":{"type":"integer"},"observed":{"type":"integer"}},"required":["count","observed"]},"EchoParams":{"type":"object","properties":{"n":{"type":"integer"}},"required":["n"]}}}"##)

        let bridge = try await connectedBridge(forModules: ["lazywire"])
        try LazyWireModule.register(on: bridge)

        // The result the handler built with its lazy storage initialized still
        // encodes without the lazy member.
        let reported = try await call(bridge, #"{"id":"1","method":"lazywire.report"}"#)
        XCTAssertEqual(reported, ["id": "1", "result": ["count": 3, "observed": 7]])
        // The params decode ignores the lazy member's key.
        let echoed = try await call(bridge, #"{"id":"2","method":"lazywire.echo","params":{"n":2,"memo":99}}"#)
        XCTAssertEqual(echoed, ["id": "2", "result": 2])
    }

    @MainActor
    func testTheDefinitionNamesTheBareCaseNameTheEncoderWrites() async throws {
        // The compiled fixture is the point: the definition must name the
        // value the encoder writes for the backticked case — the bare
        // identifier "default", not the source spelling with its escaping.
        // The comparison is against what JSONEncoder actually produces, not
        // against another expected string.
        let encoder = JSONEncoder()
        var written: [JSONValue] = []
        for mode in [EscapedModule.Mode.default, .custom] {
            let data = try encoder.encode(mode)
            written.append(try JSONParser.parse(String(decoding: data, as: UTF8.self)))
        }
        XCTAssertEqual(written, [.string("default"), .string("custom-value")])

        let definition = try JSONParser.parse(EscapedModule.methodDefinitionJSON)
        let listed = member("enum", of: member("Mode", of: member("$defs", of: definition) ?? .null) ?? .null)
        XCTAssertEqual(listed, JSONValue.array(written))

        // And the registered handler decodes and answers with the same wire
        // value the definition names.
        let bridge = try await connectedBridge(forModules: ["escaped"])
        try EscapedModule.register(on: bridge)
        let described = try await call(bridge, #"{"id":"1","method":"escaped.describe","params":{"mode":"default"}}"#)
        XCTAssertEqual(described, ["id": "1", "result": ["mode": "default"]])
    }

    @MainActor
    func testAPrivateModuleRegistersThroughASameFileCaller() async throws {
        // The compiled fixture is the point: PrivateModule and its same-file
        // caller only build if the generated helpers carry an access the
        // caller can reach — a file-scope `private` type is nameable in the
        // file, but its `private` members are not. The assertions check both
        // helpers really run.
        let bridge = try await connectedBridge(forModules: ["privatemod"])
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

        try registerPrivateModule(on: bridge)

        let delivered = try transport.delivered.map { try JSONParser.parse($0) }
        XCTAssertEqual(delivered, [["event": "privatemod.ping"]])
        let doubled = try await call(bridge, #"{"id":"1","method":"privatemod.double","params":{"n":2}}"#)
        XCTAssertEqual(doubled, ["id": "1", "result": 4])
    }

    @MainActor
    func testAPrivatePayloadHelperIsCallableFromInsideTheModule() async throws {
        // The compiled fixture is the point: PrivateTickModule only builds if
        // the generated emit helper's access is legal for a `private` payload
        // (a `fileprivate` helper cannot expose the type in its signature),
        // and emitTickFromInside only compiles if the private helper is
        // reachable from inside the module. The assertion checks the event is
        // really delivered.
        let bridge = try await connectedBridge(forModules: ["privatetick"])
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

        try PrivateTickModule.emitTickFromInside(on: bridge)

        let delivered = try transport.delivered.map { try JSONParser.parse($0) }
        XCTAssertEqual(delivered, [["event": "privatetick.tick", "data": ["count": 7]]])
    }

    @MainActor
    func testANestedRecordNamedVoidIsTheResultTheDefinitionDescribes() async throws {
        // The name matches the standard library's Void, but inside the module
        // it resolves to the record: the definition describes the record as
        // the result (not null), and the registered handler really returns
        // it. The compiled fixture VoidModule is the point: the generated
        // registration only builds if the result type resolves to the record.
        XCTAssertEqual(
            VoidModule.methodDefinitionJSON,
            ##"{"format":1,"module":"voidmod","methods":{"check":{"result":{"$ref":"#/$defs/Void"}}},"events":{},"$defs":{"Void":{"type":"object","properties":{"flag":{"type":"boolean"}},"required":["flag"]}}}"##)

        let bridge = try await connectedBridge(forModules: ["voidmod"])
        try VoidModule.register(on: bridge)
        let result = try await call(bridge, #"{"id":"1","method":"voidmod.check"}"#)
        XCTAssertEqual(result, ["id": "1", "result": ["flag": true]])
    }

    /// The member `key` of `value`, when `value` is an object.
    private func member(_ key: String, of value: JSONValue) -> JSONValue? {
        guard case .object(let members) = value else { return nil }
        return members[JSONValue.Key(key)]
    }
}