// The expansion tests drive the macro implementation directly, so they need
// the `SlimBridgeMacroImplementation` plugin module, which only exists for the
// host: an iOS simulator build of the test target cannot resolve it, and the
// conformance lane builds the tests for the simulator (the umbrella scheme's
// build-for-testing). The guard keeps the suite host-only; the conformance
// tests, which do not import the plugin, still run everywhere.
#if canImport(SlimBridgeMacroImplementation)
import SwiftSyntaxMacros
import SwiftSyntaxMacrosTestSupport
import XCTest
import SlimBridgeMacroImplementation

/// The macro expansion tests of issue #54: the generated members and the
/// definition JSON for a module that exercises every shape the format
/// describes, and one test per diagnostic. A module with any diagnostic is
/// not generated at all: the expansion adds no members.
final class MacroExpansionTests: XCTestCase {
    private func expansionMacros() -> [String: Macro.Type] {
        [
            "SlimBridgeModule": SlimBridgeModuleMacro.self,
            "SlimBridgeMethod": SlimBridgeMethodMacro.self,
            "SlimBridgeEvent": SlimBridgeEventMacro.self,
        ]
    }

    // MARK: - Generated members

    func testGeneratesTheRegistrationHelpersAndTheDefinitionFile() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("math")
            struct Math {
                struct AddParams: Codable, Sendable {
                    var a: Int
                    var b: Int
                }

                @SlimBridgeMethod
                static func add(_ params: AddParams) async throws -> Int {
                    params.a + params.b
                }

                @SlimBridgeEvent("appActive")
                static func appActive() {}
            }
            """,
            expandedSource: """
            struct Math {
                struct AddParams: Codable, Sendable {
                    var a: Int
                    var b: Int
                }
                static func add(_ params: AddParams) async throws -> Int {
                    params.a + params.b
                }
                static func appActive() {}

                static var moduleName: Swift.String {
                    "math"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"math\\",\\"methods\\":{\\"add\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/AddParams\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{\\"appActive\\":{}},\\"$defs\\":{\\"AddParams\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"a\\":{\\"type\\":\\"integer\\"},\\"b\\":{\\"type\\":\\"integer\\"}},\\"required\\":[\\"a\\",\\"b\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("math.add") { (params: AddParams) async throws -> Int in
                            let invoke: (AddParams) async throws -> Int = Self.add(_:)
                            return try await invoke(params)
                        }
                        installed.append("math.add")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                @MainActor static func emitAppActive(on bridge: SlimBridge.Bridge) throws {
                    try bridge.emit("math.appActive")
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testCoversEveryTypeShapeTheFormatDescribes() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("sensor")
            struct Sensor {
                struct Reading: Codable, Sendable {
                    var value: Double
                    var unit: Unit
                    var quality: Quality?
                }

                enum Unit: String, Codable {
                    case celsius
                    case fahrenheit = "fahrenheit-degrees"
                }

                enum Quality: Int, Codable {
                    case q0 = 0
                    case q1 = 1
                    case q2 = 2
                }

                struct Tick: Codable, Sendable {
                    var count: Int
                    var tags: [String]
                    var labels: [String: Double]
                }

                @SlimBridgeMethod
                static func reading(_ params: Reading) async throws -> Reading? {
                    params
                }

                @SlimBridgeMethod("batch")
                static func batch(_ params: [String: Reading]) async throws -> [Int] {
                    []
                }

                @SlimBridgeEvent
                static func tick(_ data: Tick) {}

                @SlimBridgeEvent("calibrationFailed")
                static func calibrationFailed() {}
            }
            """,
            expandedSource: """
            struct Sensor {
                struct Reading: Codable, Sendable {
                    var value: Double
                    var unit: Unit
                    var quality: Quality?
                }

                enum Unit: String, Codable {
                    case celsius
                    case fahrenheit = "fahrenheit-degrees"
                }

                enum Quality: Int, Codable {
                    case q0 = 0
                    case q1 = 1
                    case q2 = 2
                }

                struct Tick: Codable, Sendable {
                    var count: Int
                    var tags: [String]
                    var labels: [String: Double]
                }
                static func reading(_ params: Reading) async throws -> Reading? {
                    params
                }
                static func batch(_ params: [String: Reading]) async throws -> [Int] {
                    []
                }
                static func tick(_ data: Tick) {}
                static func calibrationFailed() {}

                static var moduleName: Swift.String {
                    "sensor"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"sensor\\",\\"methods\\":{\\"reading\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/Reading\\"},\\"result\\":{\\"anyOf\\":[{\\"$ref\\":\\"#/$defs/Reading\\"},{\\"type\\":\\"null\\"}]}},\\"batch\\":{\\"params\\":{\\"type\\":\\"object\\",\\"additionalProperties\\":{\\"$ref\\":\\"#/$defs/Reading\\"}},\\"result\\":{\\"type\\":\\"array\\",\\"items\\":{\\"type\\":\\"integer\\"}}}},\\"events\\":{\\"tick\\":{\\"data\\":{\\"$ref\\":\\"#/$defs/Tick\\"}},\\"calibrationFailed\\":{}},\\"$defs\\":{\\"Unit\\":{\\"type\\":\\"string\\",\\"enum\\":[\\"celsius\\",\\"fahrenheit-degrees\\"]},\\"Quality\\":{\\"type\\":\\"integer\\",\\"enum\\":[0,1,2]},\\"Reading\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"value\\":{\\"type\\":\\"number\\"},\\"unit\\":{\\"$ref\\":\\"#/$defs/Unit\\"},\\"quality\\":{\\"$ref\\":\\"#/$defs/Quality\\"}},\\"required\\":[\\"value\\",\\"unit\\"]},\\"Tick\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"count\\":{\\"type\\":\\"integer\\"},\\"tags\\":{\\"type\\":\\"array\\",\\"items\\":{\\"type\\":\\"string\\"}},\\"labels\\":{\\"type\\":\\"object\\",\\"additionalProperties\\":{\\"type\\":\\"number\\"}}},\\"required\\":[\\"count\\",\\"tags\\",\\"labels\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("sensor.reading") { (params: Reading) async throws -> Reading? in
                            let invoke: (Reading) async throws -> Reading? = Self.reading(_:)
                            return try await invoke(params)
                        }
                        installed.append("sensor.reading")
                        try bridge.register("sensor.batch") { (params: [String: Reading]) async throws -> [Int] in
                            let invoke: ([String: Reading]) async throws -> [Int] = Self.batch(_:)
                            return try await invoke(params)
                        }
                        installed.append("sensor.batch")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                @MainActor static func emitTick(on bridge: SlimBridge.Bridge, _ data: Tick) throws {
                    let encoded = try SlimBridge.JSONValue.encode(data)
                    try bridge.emit("sensor.tick", data: encoded)
                }

                @MainActor static func emitCalibrationFailed(on bridge: SlimBridge.Bridge) throws {
                    try bridge.emit("sensor.calibrationFailed")
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Double.Type = Double.self
                    let _: Swift.Int.Type = Int.self
                    let _: Swift.String.Type = String.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testGeneratedMembersMirrorTheTypeAccessLevel() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("pub")
            public struct Pub {
                @SlimBridgeMethod
                static func ping() async throws {}
            }
            """,
            expandedSource: """
            public struct Pub {
                static func ping() async throws {}

                public static var moduleName: Swift.String {
                    "pub"
                }

                public static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"pub\\",\\"methods\\":{\\"ping\\":{\\"result\\":{\\"type\\":\\"null\\"}}},\\"events\\":{}}"
                }

                @MainActor public static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("pub.ping") { () async throws in
                            let invoke: () async throws -> () = Self.ping
                            try await invoke()
                        }
                        installed.append("pub.ping")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testGeneratedMembersOfAPrivateTypeAreFileprivate() {
        // A file-scope `private` type is nameable by declarations elsewhere
        // in the file, but its `private` members are not accessible to them:
        // the generated helpers carry `fileprivate`, the access the type's
        // own visibility gives its callers. The compiled fixture is
        // PrivateModule in MacroModuleTests, which calls the helpers from a
        // same-file function.
        assertMacroExpansion(
            """
            @SlimBridgeModule("priv")
            private struct Priv {
                @SlimBridgeMethod
                static func ping() async throws {}
            }
            """,
            expandedSource: """
            private struct Priv {
                static func ping() async throws {}

                fileprivate static var moduleName: Swift.String {
                    "priv"
                }

                fileprivate static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"priv\\",\\"methods\\":{\\"ping\\":{\\"result\\":{\\"type\\":\\"null\\"}}},\\"events\\":{}}"
                }

                @MainActor fileprivate static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("priv.ping") { () async throws in
                            let invoke: () async throws -> () = Self.ping
                            try await invoke()
                        }
                        installed.append("priv.ping")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testTheImplicitRawValueOfABackedCaseNameIsTheBareIdentifier() {
        // Swift synthesizes the raw value of a backticked case from the bare
        // identifier: the backticks are source escaping, not part of the value
        // Codable encodes, so the definition names "default" (the compiled
        // fixture is EscapedModule in MacroModuleTests, which compares the
        // definition with the value the encoder writes).
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                enum E: String, Codable {
                    case `default`
                    case other = "other-value"
                }

                @SlimBridgeMethod
                static func f() async throws -> E { .default }
            }
            """,
            expandedSource: """
            struct S {
                enum E: String, Codable {
                    case `default`
                    case other = "other-value"
                }
                static func f() async throws -> E { .default }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"f\\":{\\"result\\":{\\"$ref\\":\\"#/$defs/E\\"}}},\\"events\\":{},\\"$defs\\":{\\"E\\":{\\"type\\":\\"string\\",\\"enum\\":[\\"default\\",\\"other-value\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.f") { () async throws -> E in
                            let invoke: () async throws -> E = Self.f
                            return try await invoke()
                        }
                        installed.append("m.f")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testTheImplicitWireKeyOfABackedPropertyAndCaseIsTheBareIdentifier() {
        // The same escaping rule for the record wire keys: a backticked
        // property and its CodingKeys case name the key "default", the value
        // the synthesized Codable reads and writes, not the source spelling.
        assertMacroExpansion(
            """
            @SlimBridgeModule("keys")
            struct S {
                struct Summary: Codable, Sendable {
                    var `default`: Int
                    var label: String

                    enum CodingKeys: String, CodingKey {
                        case `default`
                        case label
                    }
                }

                @SlimBridgeMethod
                static func summary(_ params: Summary) async throws -> Int {
                    params.`default`
                }
            }
            """,
            expandedSource: """
            struct S {
                struct Summary: Codable, Sendable {
                    var `default`: Int
                    var label: String

                    enum CodingKeys: String, CodingKey {
                        case `default`
                        case label
                    }
                }
                static func summary(_ params: Summary) async throws -> Int {
                    params.`default`
                }

                static var moduleName: Swift.String {
                    "keys"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"keys\\",\\"methods\\":{\\"summary\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/Summary\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"Summary\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"default\\":{\\"type\\":\\"integer\\"},\\"label\\":{\\"type\\":\\"string\\"}},\\"required\\":[\\"default\\",\\"label\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("keys.summary") { (params: Summary) async throws -> Int in
                            let invoke: (Summary) async throws -> Int = Self.summary(_:)
                            return try await invoke(params)
                        }
                        installed.append("keys.summary")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                    let _: Swift.String.Type = String.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testTheImplicitMemberNameOfABackedFunctionNameIsTheBareIdentifier() {
        // The same escaping rule for the member name taken from a backticked
        // function name: the wire name is "default", while the generated call
        // keeps the escaping (Self.`default`() is how Swift names it).
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                @SlimBridgeMethod
                static func `default`() async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                static func `default`() async throws -> Int { 1 }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"default\\":{\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.default") { () async throws -> Int in
                            let invoke: () async throws -> Int = Self.`default`
                            return try await invoke()
                        }
                        installed.append("m.default")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testAMethodAndAnEventCanShareAMemberName() {
        // Methods and events are separate namespaces (protocol §8).
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                @SlimBridgeMethod("ping")
                static func sendPing() async throws -> Int { 1 }

                @SlimBridgeEvent("ping")
                static func pingEvent() {}
            }
            """,
            expandedSource: """
            struct S {
                static func sendPing() async throws -> Int { 1 }
                static func pingEvent() {}

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"ping\\":{\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{\\"ping\\":{}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.ping") { () async throws -> Int in
                            let invoke: () async throws -> Int = Self.sendPing
                            return try await invoke()
                        }
                        installed.append("m.ping")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                @MainActor static func emitPing(on bridge: SlimBridge.Bridge) throws {
                    try bridge.emit("m.ping")
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testAcceptsAMixedStructClassCycleReachedFromTheStruct() {
        // The cycle struct -> class -> struct embeds the struct by value in
        // the class but holds the class as a reference, so its Swift storage
        // is finite: only cycles whose every edge is by value are rejected
        // (spec/method-definitions.md, record cycles). Here the module
        // reaches the cycle from the struct.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct Node: Codable {
                    var link: Link?
                }

                final class Link: Codable {
                    var back: Node?
                }

                @SlimBridgeMethod
                static func f(_ p: Node) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct Node: Codable {
                    var link: Link?
                }

                final class Link: Codable {
                    var back: Node?
                }
                static func f(_ p: Node) async throws -> Int { 1 }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"f\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/Node\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"Link\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"back\\":{\\"$ref\\":\\"#/$defs/Node\\"}}},\\"Node\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"link\\":{\\"$ref\\":\\"#/$defs/Link\\"}}}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.f") { (params: Node) async throws -> Int in
                            let invoke: (Node) async throws -> Int = Self.f(_:)
                            return try await invoke(params)
                        }
                        installed.append("m.f")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testAcceptsAMixedStructClassCycleReachedFromTheClass() {
        // The same cycle as the test above, reached from the class: the
        // definition does not depend on which type the module references
        // first.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct Node: Codable {
                    var link: Link?
                }

                final class Link: Codable {
                    var back: Node?
                }

                @SlimBridgeMethod
                static func f(_ p: Link) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct Node: Codable {
                    var link: Link?
                }

                final class Link: Codable {
                    var back: Node?
                }
                static func f(_ p: Link) async throws -> Int { 1 }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"f\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/Link\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"Node\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"link\\":{\\"$ref\\":\\"#/$defs/Link\\"}}},\\"Link\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"back\\":{\\"$ref\\":\\"#/$defs/Node\\"}}}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.f") { (params: Link) async throws -> Int in
                            let invoke: (Link) async throws -> Int = Self.f(_:)
                            return try await invoke(params)
                        }
                        installed.append("m.f")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testAcceptsARecursiveArrayMember() {
        // An array element sits behind an indirection, so a struct holding
        // `[Self]` has finite storage and the cycle is fine.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct Node: Codable {
                    var children: [Node]
                }

                @SlimBridgeMethod
                static func f(_ p: Node) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct Node: Codable {
                    var children: [Node]
                }
                static func f(_ p: Node) async throws -> Int { 1 }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"f\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/Node\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"Node\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"children\\":{\\"type\\":\\"array\\",\\"items\\":{\\"$ref\\":\\"#/$defs/Node\\"}}},\\"required\\":[\\"children\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.f") { (params: Node) async throws -> Int in
                            let invoke: (Node) async throws -> Int = Self.f(_:)
                            return try await invoke(params)
                        }
                        installed.append("m.f")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testKeepsStoredPropertiesWithObserversInRecordDefinitions() {
        // A stored property with willSet/didSet observers takes part in the
        // synthesized Codable: the definition lists it like any other stored
        // member, required exactly when the decoder would require it (a
        // non-optional member).
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable {
                    var count: Int = 0 {
                        didSet { }
                    }

                    var label: String? = nil {
                        willSet { }
                    }
                }

                @SlimBridgeMethod
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable {
                    var count: Int = 0 {
                        didSet { }
                    }

                    var label: String? = nil {
                        willSet { }
                    }
                }
                static func f(_ p: P) async throws -> Int { 1 }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"f\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/P\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"P\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"count\\":{\\"type\\":\\"integer\\"},\\"label\\":{\\"type\\":\\"string\\"}},\\"required\\":[\\"count\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.f") { (params: P) async throws -> Int in
                            let invoke: (P) async throws -> Int = Self.f(_:)
                            return try await invoke(params)
                        }
                        installed.append("m.f")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                    let _: Swift.String.Type = String.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    // MARK: - Diagnostics: the module

    func testRefusesAModuleThatIsNotOneSegment() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("Bad-Name")
            struct M {}
            """,
            expandedSource: "struct M {}",
            diagnostics: [
                DiagnosticSpec(
                    message: "the module name \"Bad-Name\" is not one lowerCamelCase segment (protocol §8)",
                    line: 1, column: 1),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesTheReservedModule() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("slimbridge")
            struct M {}
            """,
            expandedSource: "struct M {}",
            diagnostics: [
                DiagnosticSpec(
                    message: "the module \"slimbridge\" is reserved for the protocol itself (protocol §8)",
                    line: 1, column: 1),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAMissingModuleName() {
        assertMacroExpansion(
            """
            @SlimBridgeModule
            struct M {}
            """,
            expandedSource: "struct M {}",
            diagnostics: [
                DiagnosticSpec(
                    message: "@SlimBridgeModule takes the module name as a string literal argument: @SlimBridgeModule(\"math\")",
                    line: 1, column: 1),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesApplicationToANonTypeDeclaration() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            protocol P {}
            """,
            expandedSource: "protocol P {}",
            diagnostics: [
                DiagnosticSpec(
                    message: "@SlimBridgeModule can only be applied to a struct, class, enum, or actor: it generates static members of the type",
                    line: 1, column: 1),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAGenericModuleType() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S<T> {}
            """,
            expandedSource: "struct S<T> {}",
            diagnostics: [
                DiagnosticSpec(
                    message: "a module type cannot be generic: the generated members are static and the definition file describes one fixed shape",
                    line: 1, column: 1),
            ],
            macros: expansionMacros()
        )
    }

    // MARK: - Diagnostics: the members

    func testRefusesANonStaticMethod() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                @SlimBridgeMethod
                func f() async throws {}
            }
            """,
            expandedSource: """
            struct S {
                func f() async throws {}
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "@SlimBridgeMethod must be applied to a static function: the generated handler is a @Sendable closure and captures no instance",
                    line: 3, column: 5),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAnInvalidMemberName() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                @SlimBridgeMethod("Bad")
                static func f() async throws {}
            }
            """,
            expandedSource: """
            struct S {
                static func f() async throws {}
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the member name \"Bad\" is not one lowerCamelCase segment (protocol §8)",
                    line: 3, column: 5),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesANameOverTheLengthLimit() {
        let longName = String(repeating: "a", count: 127)
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                @SlimBridgeMethod("\(longName)")
                static func f() async throws {}
            }
            """,
            expandedSource: """
            struct S {
                static func f() async throws {}
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the name \"m.\(longName)\" is longer than 128 characters (protocol §8)",
                    line: 3, column: 5),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesDuplicateMethodNames() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                @SlimBridgeMethod("dup")
                static func f() async throws {}

                @SlimBridgeMethod("dup")
                static func g() async throws {}
            }
            """,
            expandedSource: """
            struct S {
                static func f() async throws {}
                static func g() async throws {}
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the method \"m.dup\" is declared more than once",
                    line: 6, column: 5),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesDuplicateEventNames() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                @SlimBridgeEvent("dup")
                static func f() {}

                @SlimBridgeEvent("dup")
                static func g() {}
            }
            """,
            expandedSource: """
            struct S {
                static func f() {}
                static func g() {}
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the event \"m.dup\" is declared more than once",
                    line: 6, column: 5),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAMethodWithTwoParameters() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                @SlimBridgeMethod
                static func f(_ a: Int, _ b: Int) async throws {}
            }
            """,
            expandedSource: """
            struct S {
                static func f(_ a: Int, _ b: Int) async throws {}
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "a bridge method takes at most one parameter: the params value",
                    line: 3, column: 5),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAnEventWithTwoParameters() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                @SlimBridgeEvent
                static func f(_ a: Int, _ b: Int) {}
            }
            """,
            expandedSource: """
            struct S {
                static func f(_ a: Int, _ b: Int) {}
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "a bridge event takes at most one parameter: the payload value",
                    line: 3, column: 5),
            ],
            macros: expansionMacros()
        )
    }

    // MARK: - Diagnostics: the types

    func testRefusesScalarParams() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                @SlimBridgeMethod
                static func f(_ count: Int) async throws -> Int { count }
            }
            """,
            expandedSource: """
            struct S {
                static func f(_ count: Int) async throws -> Int { count }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the params of a bridge method must be a record (a Codable struct or class declared in the module) or a map ([String: Value]); the definition file describes an object",
                    line: 4, column: 28),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesATypeOutsideTheModule() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                @SlimBridgeMethod
                static func f() async throws -> Date { Date() }
            }
            """,
            expandedSource: """
            struct S {
                static func f() async throws -> Date { Date() }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "unsupported type Date: not a scalar, and no type of that name is declared inside the module (a macro only sees the declaration it is attached to)",
                    line: 4, column: 37),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAUseOfAModuleLocalTypealias() {
        // A typealias declared inside the module shadows the scalar the name
        // matches: `typealias Int = String` makes `var value: Int` decode a
        // string, while the name matches the integer scalar. The macro cannot
        // resolve what the alias names, so the use is diagnosed instead of
        // emitting the scalar the name matches (the compiled counterpart of
        // the nested-struct shadowing fixture in MacroModuleTests).
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                typealias Int = String

                struct P: Codable, Sendable {
                    var value: Int
                }

                @SlimBridgeMethod
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                typealias Int = String

                struct P: Codable, Sendable {
                    var value: Int
                }
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type Int is a typealias declared inside the module: the macro cannot resolve what the alias names (a macro only sees the declaration it is attached to), so the wire type behind the use is unknowable; use the aliased type directly, or declare that type inside the module",
                    line: 6, column: 20),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesARecordLocalTypealiasShadowingAScalar() {
        // The record's own scope: `typealias Int = String` inside the params
        // record shadows the scalar for every member of that record (a
        // record-local alias also shadows a module type of the same name),
        // while the module-level check only sees the module's own aliases.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    typealias Int = String
                    var value: Int
                }

                @SlimBridgeMethod
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    typealias Int = String
                    var value: Int
                }
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type Int is a typealias declared inside the module: the macro cannot resolve what the alias names (a macro only sees the declaration it is attached to), so the wire type behind the use is unknowable; use the aliased type directly, or declare that type inside the module",
                    line: 5, column: 20),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesARecordLocalTypeShadowingAScalar() {
        // Inside the record `Int` resolves to the record-local struct, while
        // the name matches the integer scalar: the definition would
        // advertise an integer for a member that decodes an object, and a
        // caller following it gets -32602. The $defs keys are the bare type
        // names shared across the module, so a record-local type is
        // diagnosed rather than referenced.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    struct Int: Codable, Sendable {
                        var flag: Bool
                    }
                    var value: Int
                }

                @SlimBridgeMethod
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    struct Int: Codable, Sendable {
                        var flag: Bool
                    }
                    var value: Int
                }
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type Int is declared inside the record P: inside the record Swift resolves the name to the record-local declaration, not to the scalar or the module-level type the name matches, and the definition file's $defs keys are the bare type names shared across the module, so a record-local type cannot be referenced; declare the type inside the module type instead",
                    line: 7, column: 20),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesADeclarationMacroOnANonFunction() {
        // The attribute generates a handler that forwards to the declared
        // function: on a property the name would be silently left
        // unregistered, and a call would answer -32601. The peer macros
        // expand to nothing, so the placement is checked in the module walk.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                @SlimBridgeMethod
                static let ping = { 1 }
            }
            """,
            expandedSource: """
            struct S {
                static let ping = { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "@SlimBridgeMethod applies to a function: the generated handler forwards the call to the declared function, so on this declaration nothing is registered for the name and a call answers -32601",
                    line: 3, column: 5),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesACodingKeysTypealias() {
        // A record whose CodingKeys is a typealias: synthesis uses the enum
        // the alias names (the wire keys are its raw values), but the
        // definition walk reads the enum named CodingKeys and finds none, so
        // it would default to the property names. The macro cannot resolve
        // the alias: diagnose instead of publishing the wrong keys.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    var count: Int

                    enum Keys: String, CodingKey {
                        case count = "total"
                    }

                    typealias CodingKeys = Keys
                }

                @SlimBridgeMethod
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    var count: Int

                    enum Keys: String, CodingKey {
                        case count = "total"
                    }

                    typealias CodingKeys = Keys
                }
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the record declares its CodingKeys through a typealias: the wire keys come from the enum the alias names, which the macro cannot resolve (a macro only sees the declaration it is attached to); declare the CodingKeys enum directly, without an alias",
                    line: 10, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAEscapedCodingKeysTypealias() {
        // `` typealias `CodingKeys` = Keys `` renames the key map exactly
        // like the bare spelling: the alias check compares the bare name, so
        // the record is refused instead of defaulting to the property names
        // the wire never carries.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    var count: Int

                    enum Keys: String, CodingKey {
                        case count = "total"
                    }

                    typealias `CodingKeys` = Keys
                }

                @SlimBridgeMethod
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    var count: Int

                    enum Keys: String, CodingKey {
                        case count = "total"
                    }

                    typealias `CodingKeys` = Keys
                }
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the record declares its CodingKeys through a typealias: the wire keys come from the enum the alias names, which the macro cannot resolve (a macro only sees the declaration it is attached to); declare the CodingKeys enum directly, without an alias",
                    line: 10, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testMapsAnEscapedCodingKeysEnumNameToTheWireKeys() {
        // `` enum `CodingKeys` `` declares the enum synthesis reads (verified:
        // the encoder writes the aliased raw value), and the lookup compares
        // the bare name: the renamed wire key reaches the definition instead
        // of the property name the decoder never carries.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    var count: Int

                    enum `CodingKeys`: String, CodingKey {
                        case count = "total"
                    }
                }

                @SlimBridgeMethod
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    var count: Int

                    enum `CodingKeys`: String, CodingKey {
                        case count = "total"
                    }
                }
                static func f(_ p: P) async throws -> Int { 1 }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"f\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/P\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"P\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"total\\":{\\"type\\":\\"integer\\"}},\\"required\\":[\\"total\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.f") { (params: P) async throws -> Int in
                            let invoke: (P) async throws -> Int = Self.f(_:)
                            return try await invoke(params)
                        }
                        installed.append("m.f")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testRefusesAConditionallyCompiledAttribute() {
        // `#if` may surround the attribute itself (verified: valid Swift, and
        // the block lands in the function's attribute list, which the
        // declaration-level member walk never sees). The method would be
        // registered only in the active configuration, while the generated
        // definition is one fixed file: diagnose the block.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                #if DEBUG
                @SlimBridgeMethod
                #endif
                static func f() async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                static func f() async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "a declaration inside a conditional compilation block (#if) makes the module's wire shape depend on the build configuration, but the definition file describes one fixed shape and the macro cannot evaluate #if: move the declaration out of the conditional block",
                    line: 3, column: 5),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAVoidTypealiasAsAResult() {
        // `typealias Void = Int` inside the module shadows the standard
        // library's Void: the return clause is a result type, not "no
        // result", so it goes through the type resolver, which diagnoses the
        // alias instead of the definition advertising null.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                typealias Void = Int

                @SlimBridgeMethod
                static func f() async throws -> Void { 1 }
            }
            """,
            expandedSource: """
            struct S {
                typealias Void = Int
                static func f() async throws -> Void { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type Void is a typealias declared inside the module: the macro cannot resolve what the alias names (a macro only sees the declaration it is attached to), so the wire type behind the use is unknowable; use the aliased type directly, or declare that type inside the module",
                    line: 6, column: 37),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesARecordLocalTypeWithMixedSpelling() {
        // The record declares `` struct `Int` `` (backticked) but uses the
        // bare `Int`: the declaration token keeps the backticks, so the
        // shadowing check compares the bare names on both sides. The
        // definition must not advertise an integer for a member that decodes
        // the record-local object.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    struct `Int`: Codable, Sendable {
                        var flag: Bool
                    }

                    var value: Int
                }

                @SlimBridgeMethod
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    struct `Int`: Codable, Sendable {
                        var flag: Bool
                    }

                    var value: Int
                }
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type Int is declared inside the record P: inside the record Swift resolves the name to the record-local declaration, not to the scalar or the module-level type the name matches, and the definition file's $defs keys are the bare type names shared across the module, so a record-local type cannot be referenced; declare the type inside the module type instead",
                    line: 8, column: 20),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAConditionallyCompiledRecordMember() {
        // A macro cannot evaluate #if (the plugin runs without the target's
        // build configuration): the record member would exist only in some
        // configurations, so the required wire keys would differ between them
        // and one fixed definition file could not describe the record.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    var id: Int
                    #if os(iOS)
                    var count: Int
                    #endif
                }

                @SlimBridgeMethod
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    var id: Int
                    #if os(iOS)
                    var count: Int
                    #endif
                }
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "a declaration inside a conditional compilation block (#if) makes the module's wire shape depend on the build configuration, but the definition file describes one fixed shape and the macro cannot evaluate #if: move the declaration out of the conditional block",
                    line: 5, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAConditionallyCompiledMethod() {
        // A method wrapped in #if would be registered only in the active
        // configuration, while the generated definition is one fixed file:
        // the module is refused instead of describing one branch silently.
        // Two nested blocks: the check walks through the outer one, or the
        // method under it would be seen by neither the check nor the
        // collectors and answer -32601.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                #if os(iOS)
                #if DEBUG
                @SlimBridgeMethod
                static func f() async throws -> Int { 1 }
                #endif
                #endif
            }
            """,
            expandedSource: """
            struct S {
                #if os(iOS)
                #if DEBUG
                static func f() async throws -> Int { 1 }
                #endif
                #endif
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "a declaration inside a conditional compilation block (#if) makes the module's wire shape depend on the build configuration, but the definition file describes one fixed shape and the macro cannot evaluate #if: move the declaration out of the conditional block",
                    line: 3, column: 5),
            ],
            macros: expansionMacros()
        )
    }

    func testAnEmitHelperWithAPrivatePayloadIsPrivate() {
        // Swift rejects a signature that exposes a type less visible than the
        // declaration: the helper with the `private` payload takes the
        // payload's access, while the payload-free helper keeps the access
        // the module's own visibility gives it. The payload reference is
        // written escaped (`` `Tick` ``): the access lookup compares the bare
        // names, so the helper still takes the payload's access. The compiled
        // fixture is PrivateTickModule in MacroModuleTests, which calls the
        // private helper from inside the module.
        assertMacroExpansion(
            """
            @SlimBridgeModule("priv")
            private struct Priv {
                private struct Tick: Codable, Sendable {
                    var count: Int
                }

                @SlimBridgeEvent("tick")
                private static func tick(_ data: `Tick`) {}

                @SlimBridgeEvent("ping")
                static func ping() {}
            }
            """,
            expandedSource: """
            private struct Priv {
                private struct Tick: Codable, Sendable {
                    var count: Int
                }
                private static func tick(_ data: `Tick`) {}
                static func ping() {}

                fileprivate static var moduleName: Swift.String {
                    "priv"
                }

                fileprivate static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"priv\\",\\"methods\\":{},\\"events\\":{\\"tick\\":{\\"data\\":{\\"$ref\\":\\"#/$defs/Tick\\"}},\\"ping\\":{}},\\"$defs\\":{\\"Tick\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"count\\":{\\"type\\":\\"integer\\"}},\\"required\\":[\\"count\\"]}}}"
                }

                @MainActor fileprivate static func register(on bridge: SlimBridge.Bridge) throws {
                }

                @MainActor private static func emitTick(on bridge: SlimBridge.Bridge, _ data: `Tick`) throws {
                    let encoded = try SlimBridge.JSONValue.encode(data)
                    try bridge.emit("priv.tick", data: encoded)
                }

                @MainActor fileprivate static func emitPing(on bridge: SlimBridge.Bridge) throws {
                    try bridge.emit("priv.ping")
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testRefusesATypeThatIsNotCodable() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P {
                    var x: Int
                }

                @SlimBridgeMethod
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P {
                    var x: Int
                }
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type P must conform to Codable: the definition file describes how it encodes, and the generated handlers decode and encode it",
                    line: 8, column: 24),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesARecordCycleThroughAStruct() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct A: Codable {
                    var b: B?
                }

                struct B: Codable {
                    var a: A?
                }

                @SlimBridgeMethod
                static func f(_ p: A) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct A: Codable {
                    var b: B?
                }

                struct B: Codable {
                    var a: A?
                }
                static func f(_ p: A) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type A references itself through by-value structs, which cannot have a finite size; declare it as a final class so the reference breaks the cycle (spec/method-definitions.md §8)",
                    line: 8, column: 16),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAnIntegerEnumWithoutRawValues() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                enum E: Int, Codable {
                    case one
                }

                @SlimBridgeMethod
                static func f() async throws -> E { .one }
            }
            """,
            expandedSource: """
            struct S {
                enum E: Int, Codable {
                    case one
                }
                static func f() async throws -> E { .one }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "integer enum case one must declare an explicit integer raw value",
                    line: 4, column: 14),
            ],
            macros: expansionMacros()
        )
    }

    func testMapsExplicitCodingKeysToTheWireFormat() {
        // An explicit CodingKeys renames the wire keys: the definition file
        // must name the keys the synthesized Codable reads and writes, and a
        // property no case names takes no part in the wire format.
        assertMacroExpansion(
            """
            @SlimBridgeModule("keys")
            struct S {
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
            """,
            expandedSource: """
            struct S {
                struct Summary: Codable, Sendable {
                    var count: Int
                    var note: String?
                    var hidden: Int = 0

                    enum CodingKeys: String, CodingKey {
                        case count = "total"
                        case note
                    }
                }
                static func summary(_ params: Summary) async throws -> Int {
                    params.count
                }

                static var moduleName: Swift.String {
                    "keys"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"keys\\",\\"methods\\":{\\"summary\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/Summary\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"Summary\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"total\\":{\\"type\\":\\"integer\\"},\\"note\\":{\\"type\\":\\"string\\"}},\\"required\\":[\\"total\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("keys.summary") { (params: Summary) async throws -> Int in
                            let invoke: (Summary) async throws -> Int = Self.summary(_:)
                            return try await invoke(params)
                        }
                        installed.append("keys.summary")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                    let _: Swift.String.Type = String.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testRefusesACodingKeysWithANonStringRawType() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    var count: Int

                    enum CodingKeys: Int, CodingKey {
                        case count = 0
                    }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { params.count }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    var count: Int

                    enum CodingKeys: Int, CodingKey {
                        case count = 0
                    }
                }
                static func f(_ params: P) async throws -> Int { params.count }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "a CodingKeys enum must declare String as its raw type: the synthesized keys are the raw values, and the definition file names them as strings",
                    line: 6, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesACodingKeysWithANonCaseMember() {
        // A hand-written stringValue can transform the keys, so only a
        // case-only enum guarantees the wire keys are the raw values.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    var count: Int

                    enum CodingKeys: String, CodingKey {
                        case count = "total"
                        var stringValue: String { rawValue }
                    }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { params.count }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    var count: Int

                    enum CodingKeys: String, CodingKey {
                        case count = "total"
                        var stringValue: String { rawValue }
                    }
                }
                static func f(_ params: P) async throws -> Int { params.count }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "a CodingKeys enum can only declare cases: another member makes the wire keys no longer the raw values the definition file can name",
                    line: 8, column: 13),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAnEscapedEnumRawValue() {
        // The test source carries \\u{41} so the module source contains the
        // escape sequence \u{41}: Codable encodes it as "A", while the macro
        // sees the source spelling, so the definition cannot name the value.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                enum E: String, Codable {
                    case a = "\\u{41}"
                }

                @SlimBridgeMethod
                static func f() async throws -> E { .a }
            }
            """,
            expandedSource: """
            struct S {
                enum E: String, Codable {
                    case a = "\\u{41}"
                }
                static func f() async throws -> E { .a }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the raw value of case a must be a plain string literal without escape sequences: the definition file names the encoded value, and a macro cannot evaluate escapes",
                    line: 4, column: 14),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesADoubleOptional() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                @SlimBridgeMethod
                static func f() async throws -> Int?? { nil }
            }
            """,
            expandedSource: """
            struct S {
                static func f() async throws -> Int?? { nil }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "an optional cannot wrap an optional (T??); the definition format has one nullable shape",
                    line: 4, column: 37),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesADoubleOptionalRecordMember() {
        // The synthesized decoder reads an optional member with
        // decodeIfPresent, which cannot tell a missing key from an explicit
        // null: a T?? member has no wire shape the definition could name.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable {
                    var x: Int??
                }

                @SlimBridgeMethod
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable {
                    var x: Int??
                }
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "an optional member cannot wrap an optional (T??); the definition format has one nullable shape, and the synthesized decoder cannot tell a missing key from an explicit null",
                    line: 4, column: 13),
            ],
            macros: expansionMacros()
        )
    }

    func testKeepsAnInitializedLetInAResultRecord() {
        // The synthesized encoder writes an initialized let with its constant,
        // so a record only ever used as a result is fully described by the
        // definition file: the diagnosis of initialized constants is scoped to
        // the records the params coding reaches.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct R: Codable {
                    var count: Int
                    let limit: Int = 10
                }

                @SlimBridgeMethod
                static func make() async throws -> R { R(count: 1) }
            }
            """,
            expandedSource: """
            struct S {
                struct R: Codable {
                    var count: Int
                    let limit: Int = 10
                }
                static func make() async throws -> R { R(count: 1) }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"make\\":{\\"result\\":{\\"$ref\\":\\"#/$defs/R\\"}}},\\"events\\":{},\\"$defs\\":{\\"R\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"count\\":{\\"type\\":\\"integer\\"},\\"limit\\":{\\"type\\":\\"integer\\"}},\\"required\\":[\\"count\\",\\"limit\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.make") { () async throws -> R in
                            let invoke: () async throws -> R = Self.make
                            return try await invoke()
                        }
                        installed.append("m.make")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testRefusesAnInitializedLetInAParamsRecord() {
        // The synthesized decoder cannot overwrite a let bound to an initial
        // value: the handler runs with the constant whatever the caller sends
        // under its key, so the definition file must not advertise the member.
        // An uninitialized let and a var with a default value are both
        // decodable and are not diagnosed.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable {
                    var count: Int
                    let limit: Int = 10
                }

                @SlimBridgeMethod
                static func f(_ p: P) async throws -> Int { p.count }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable {
                    var count: Int
                    let limit: Int = 10
                }
                static func f(_ p: P) async throws -> Int { p.count }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "property limit is a let bound to an initial value: the synthesized decoder cannot overwrite it, so the handler always sees the constant while the definition file would advertise a member the input never carries; use a var with a default value or move the constant out of the record",
                    line: 5, column: 13),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAnInitializedLetInANestedParamsRecord() {
        // The constant breaks the input coding of the record it is declared
        // in, and that record reaches the wire nested inside the params: the
        // diagnosis follows the params coding, not only the params type.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct Limit: Codable {
                    let value: Int = 10
                }

                struct P: Codable {
                    var limit: Limit
                }

                @SlimBridgeMethod
                static func f(_ p: P) async throws -> Int { p.limit.value }
            }
            """,
            expandedSource: """
            struct S {
                struct Limit: Codable {
                    let value: Int = 10
                }

                struct P: Codable {
                    var limit: Limit
                }
                static func f(_ p: P) async throws -> Int { p.limit.value }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "property value is a let bound to an initial value: the synthesized decoder cannot overwrite it, so the handler always sees the constant while the definition file would advertise a member the input never carries; use a var with a default value or move the constant out of the record",
                    line: 4, column: 13),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAnInitializedLetInARecordUsedAsParamsAfterAResult() {
        // The definition is built once and shared by every method that
        // references the type, so the direction that reaches the record first
        // must not decide the diagnosis: `make` is declared first and builds
        // the record as a result, but `update`'s params coding reaches it too,
        // and there the constant would silently override the caller's value.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct R: Codable {
                    var count: Int
                    let limit: Int = 10
                }

                @SlimBridgeMethod
                static func make() async throws -> R { R(count: 1) }

                @SlimBridgeMethod
                static func update(_ p: R) async throws -> Int { p.count }
            }
            """,
            expandedSource: """
            struct S {
                struct R: Codable {
                    var count: Int
                    let limit: Int = 10
                }
                static func make() async throws -> R { R(count: 1) }
                static func update(_ p: R) async throws -> Int { p.count }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "property limit is a let bound to an initial value: the synthesized decoder cannot overwrite it, so the handler always sees the constant while the definition file would advertise a member the input never carries; use a var with a default value or move the constant out of the record",
                    line: 5, column: 13),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAPropertyWithoutATypeAnnotation() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable {
                    var x = 1
                }

                @SlimBridgeMethod
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable {
                    var x = 1
                }
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "property x has no explicit type; the macro needs an annotation to describe it",
                    line: 4, column: 13),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAnInvalidPropertyName() {
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable {
                    var Bad_Name: Int
                }

                @SlimBridgeMethod
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable {
                    var Bad_Name: Int
                }
                static func f(_ p: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "property name Bad_Name is not one lowerCamelCase segment (spec/method-definitions.md §6)",
                    line: 4, column: 13),
            ],
            macros: expansionMacros()
        )
    }

    func testAcceptsAWireKeyMappedFromAnInvalidSwiftName() {
        // The §6 rule binds the wire key, not the Swift name: a property
        // whose own name would fail the segment rule still produces a valid
        // definition when its CodingKeys case maps it to a valid key.
        assertMacroExpansion(
            """
            @SlimBridgeModule("keys")
            struct S {
                struct Summary: Codable, Sendable {
                    var total_count: Int

                    enum CodingKeys: String, CodingKey {
                        case total_count = "totalCount"
                    }
                }

                @SlimBridgeMethod
                static func summary(_ params: Summary) async throws -> Int {
                    params.total_count
                }
            }
            """,
            expandedSource: """
            struct S {
                struct Summary: Codable, Sendable {
                    var total_count: Int

                    enum CodingKeys: String, CodingKey {
                        case total_count = "totalCount"
                    }
                }
                static func summary(_ params: Summary) async throws -> Int {
                    params.total_count
                }

                static var moduleName: Swift.String {
                    "keys"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"keys\\",\\"methods\\":{\\"summary\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/Summary\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"Summary\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"totalCount\\":{\\"type\\":\\"integer\\"}},\\"required\\":[\\"totalCount\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("keys.summary") { (params: Summary) async throws -> Int in
                            let invoke: (Summary) async throws -> Int = Self.summary(_:)
                            return try await invoke(params)
                        }
                        installed.append("keys.summary")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testSkipsAnUnmappedPropertyBeforeValidatingItsName() {
        // A property no CodingKeys case names takes no part in the wire
        // format, so its Swift name is never validated: the §6 rule binds
        // the wire keys the definition file holds.
        assertMacroExpansion(
            """
            @SlimBridgeModule("keys")
            struct S {
                struct Summary: Codable, Sendable {
                    var count: Int
                    var Bad_Name: Int = 0

                    enum CodingKeys: String, CodingKey {
                        case count = "total"
                    }
                }

                @SlimBridgeMethod
                static func summary(_ params: Summary) async throws -> Int {
                    params.count
                }
            }
            """,
            expandedSource: """
            struct S {
                struct Summary: Codable, Sendable {
                    var count: Int
                    var Bad_Name: Int = 0

                    enum CodingKeys: String, CodingKey {
                        case count = "total"
                    }
                }
                static func summary(_ params: Summary) async throws -> Int {
                    params.count
                }

                static var moduleName: Swift.String {
                    "keys"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"keys\\",\\"methods\\":{\\"summary\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/Summary\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"Summary\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"total\\":{\\"type\\":\\"integer\\"}},\\"required\\":[\\"total\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("keys.summary") { (params: Summary) async throws -> Int in
                            let invoke: (Summary) async throws -> Int = Self.summary(_:)
                            return try await invoke(params)
                        }
                        installed.append("keys.summary")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testRefusesACodingKeysWireKeyThatIsNotOneSegment() {
        // The definition file names the wire key, so the §6 segment rule
        // applies to the CodingKeys raw value: "total_count" violates it
        // even though the property name "count" is valid.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    var count: Int

                    enum CodingKeys: String, CodingKey {
                        case count = "total_count"
                    }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { params.count }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    var count: Int

                    enum CodingKeys: String, CodingKey {
                        case count = "total_count"
                    }
                }
                static func f(_ params: P) async throws -> Int { params.count }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the wire key \"total_count\" of property count is not one lowerCamelCase segment (spec/method-definitions.md §6)",
                    line: 4, column: 13),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesDuplicateCodingKeysWireKeys() {
        // Two cases cannot rename to one key: the definition file holds one
        // member per key, and a duplicate would emit the same member twice.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    var count: Int
                    var label: String

                    enum CodingKeys: String, CodingKey {
                        case count = "total"
                        case label = "total"
                    }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { params.count }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    var count: Int
                    var label: String

                    enum CodingKeys: String, CodingKey {
                        case count = "total"
                        case label = "total"
                    }
                }
                static func f(_ params: P) async throws -> Int { params.count }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the wire key \"total\" is declared more than once: two CodingKeys cases name it, and the definition file cannot hold two members under one key",
                    line: 5, column: 13),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesARecordWithCustomCoding() {
        // The single-value fixture: a record whose own init(from:) and
        // encode(to:) use a single-value container encodes as a bare integer
        // on the wire, while the synthesized shape the macro describes would
        // be an object with a required "value" member. A client following the
        // definition would send an object and receive -32602.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct Wrapper: Codable, Sendable {
                    var value: Int

                    init(from decoder: Decoder) throws {
                        let container = try decoder.singleValueContainer()
                        value = try container.decode(Int.self)
                    }

                    func encode(to encoder: Encoder) throws {
                        var container = encoder.singleValueContainer()
                        try container.encode(value)
                    }
                }

                @SlimBridgeMethod
                static func f(_ params: Wrapper) async throws -> Int { params.value }
            }
            """,
            expandedSource: """
            struct S {
                struct Wrapper: Codable, Sendable {
                    var value: Int

                    init(from decoder: Decoder) throws {
                        let container = try decoder.singleValueContainer()
                        value = try container.decode(Int.self)
                    }

                    func encode(to encoder: Encoder) throws {
                        var container = encoder.singleValueContainer()
                        try container.encode(value)
                    }
                }
                static func f(_ params: Wrapper) async throws -> Int { params.value }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type Wrapper declares its own init(from:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 6, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesARecordWithCustomEncoding() {
        // The encode(to:) branch of the same rule: custom encoding alone
        // already replaces the synthesized conformance the definition file
        // describes.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct Wrapper: Codable, Sendable {
                    var value: Int

                    func encode(to encoder: Encoder) throws {
                        var container = encoder.singleValueContainer()
                        try container.encode(value)
                    }
                }

                @SlimBridgeMethod
                static func f(_ params: Wrapper) async throws -> Int { params.value }
            }
            """,
            expandedSource: """
            struct S {
                struct Wrapper: Codable, Sendable {
                    var value: Int

                    func encode(to encoder: Encoder) throws {
                        var container = encoder.singleValueContainer()
                        try container.encode(value)
                    }
                }
                static func f(_ params: Wrapper) async throws -> Int { params.value }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type Wrapper declares its own encode(to:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 6, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAEscapedEncodeWitness() {
        // `` func `encode`(to:) `` declares the same witness the bare name
        // declares: the token text keeps the backticks, the witness does
        // not. The escaped spelling must not bypass the custom-coding
        // check, or the definition describes the synthesized shape while
        // the wire carries the custom one.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    func `encode`(to encoder: Encoder) throws { }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    func `encode`(to encoder: Encoder) throws { }
                }
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type P declares its own encode(to:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 4, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAEscapedFromInitializer() {
        // `` init(`from`:) `` declares the same witness: the escaped label
        // must not bypass the custom-coding check either.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    var value: Int

                    init(`from` decoder: Decoder) throws { }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    var value: Int

                    init(`from` decoder: Decoder) throws { }
                }
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type P declares its own init(from:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 6, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAModuleEncoderAliasWitness() {
        // A module-level typealias for Encoder is the protocol: a witness
        // spelled through it satisfies Encodable, and the check must
        // recognize the alias instead of treating the record as synthesized.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                typealias Enc = Encoder

                struct P: Codable, Sendable {
                    var value: Int

                    func encode(to encoder: Enc) throws { }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                typealias Enc = Encoder

                struct P: Codable, Sendable {
                    var value: Int

                    func encode(to encoder: Enc) throws { }
                }
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type P declares its own encode(to:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 8, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesARecordLocalEncoderAliasWitness() {
        // The record's own typealias for Encoder works the same way: the
        // witness spelled through it is the protocol witness, in the
        // record's lexical scope.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    typealias Enc = Encoder

                    var value: Int

                    func encode(to encoder: Enc) throws { }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    typealias Enc = Encoder

                    var value: Int

                    func encode(to encoder: Enc) throws { }
                }
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type P declares its own encode(to:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 8, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAnAnyQualifiedEncoderAliasWitness() {
        // `any Swift.Encoder` combines the existential marker with the
        // module qualification in the alias: it still names the protocol,
        // so the witness spelled through the alias must be recognized. The
        // `any Swift.Encoder` written directly in a signature is a different
        // path (the witness walk's own `any` handling) and stays covered by
        // the existing tests.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                typealias WireEncoder = any Swift.Encoder

                struct P: Codable, Sendable {
                    var value: Int

                    func encode(to encoder: WireEncoder) throws { }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                typealias WireEncoder = any Swift.Encoder

                struct P: Codable, Sendable {
                    var value: Int

                    func encode(to encoder: WireEncoder) throws { }
                }
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type P declares its own encode(to:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 8, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAnAliasChainToACodingProtocolWitness() {
        // The witness is spelled through the second alias of a chain: the
        // first names the protocol (with the `any` marker and the module
        // qualification), the second names the first. The check follows the
        // chain of local aliases, so a witness hidden behind an intermediate
        // alias is not missed. A cycle guard keeps a cyclic chain from
        // looping; Swift rejects such a declaration anyway.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                typealias BaseEncoder = any Swift.Encoder
                typealias WireEncoder = BaseEncoder

                struct P: Codable, Sendable {
                    var value: Int

                    func encode(to encoder: WireEncoder) throws { }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                typealias BaseEncoder = any Swift.Encoder
                typealias WireEncoder = BaseEncoder

                struct P: Codable, Sendable {
                    var value: Int

                    func encode(to encoder: WireEncoder) throws { }
                }
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type P declares its own encode(to:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 9, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesARecordLocalAliasChainToACodingProtocolWitness() {
        // The same chain declared inside the record: the record's aliases
        // shadow the module's names in its scope, and the chain resolves
        // within the record's own scope.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    typealias BaseEncoder = any Swift.Encoder
                    typealias WireEncoder = BaseEncoder

                    var value: Int

                    func encode(to encoder: WireEncoder) throws { }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    typealias BaseEncoder = any Swift.Encoder
                    typealias WireEncoder = BaseEncoder

                    var value: Int

                    func encode(to encoder: WireEncoder) throws { }
                }
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type P declares its own encode(to:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 9, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAModuleAliasChainShadowedInRecordScope() {
        // The record shadows the chain's intermediate name, but the module
        // alias's right-hand side resolves where the alias is declared —
        // module scope — so the witness spelled through the module's
        // WireEncoder is still the protocol witness, and the record's
        // single-value encoding must not slip past the check.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                typealias BaseEncoder = any Swift.Encoder
                typealias WireEncoder = BaseEncoder

                struct P: Codable, Sendable {
                    typealias BaseEncoder = Int

                    var value: Int

                    func encode(to encoder: WireEncoder) throws { }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                typealias BaseEncoder = any Swift.Encoder
                typealias WireEncoder = BaseEncoder

                struct P: Codable, Sendable {
                    typealias BaseEncoder = Int

                    var value: Int

                    func encode(to encoder: WireEncoder) throws { }
                }
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type P declares its own encode(to:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 11, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testAcceptsARecordShadowingAModuleChainWithAnUnrelatedOverload() {
        // The inverse: the record shadows the intermediate name with a
        // coding-protocol alias, but the module chain resolves its
        // right-hand side at module scope, where the intermediate is the
        // integer. The method is an unrelated overload — the record keeps
        // its synthesized shape, and the module expands.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                typealias BaseEncoder = Int
                typealias WireEncoder = BaseEncoder

                struct P: Codable, Sendable {
                    typealias BaseEncoder = any Swift.Encoder

                    var value: Int

                    func encode(to encoder: WireEncoder) throws { }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                typealias BaseEncoder = Int
                typealias WireEncoder = BaseEncoder

                struct P: Codable, Sendable {
                    typealias BaseEncoder = any Swift.Encoder

                    var value: Int

                    func encode(to encoder: WireEncoder) throws { }
                }
                static func f(_ params: P) async throws -> Int { 1 }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"f\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/P\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"P\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"value\\":{\\"type\\":\\"integer\\"}},\\"required\\":[\\"value\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.f") { (params: P) async throws -> Int in
                            let invoke: (P) async throws -> Int = Self.f(_:)
                            return try await invoke(params)
                        }
                        installed.append("m.f")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testRefusesACrossScopeChainSharingAnAliasName() {
        // The chain starts at a record alias whose name the module also
        // declares: the record's `Wire` resolves to the module's `Via`, and
        // the module chain continues under its own names to the protocol.
        // The visited names are tracked per scope, so the two `Wire`
        // declarations — different declarations under one name — do not
        // trip the cycle guard before the resolver reaches `Swift.Encoder`.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                typealias Wire = any Swift.Encoder
                typealias Via = Wire

                struct P: Codable, Sendable {
                    typealias Wire = Via

                    var value: Int

                    func encode(to encoder: Wire) throws { }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                typealias Wire = any Swift.Encoder
                typealias Via = Wire

                struct P: Codable, Sendable {
                    typealias Wire = Via

                    var value: Int

                    func encode(to encoder: Wire) throws { }
                }
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type P declares its own encode(to:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 11, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAMapKeyShadowedByAModuleRecord() {
        // The module declares its own Codable `String` record (Hashable, so
        // it can key a dictionary): the map key is that record, and Swift's
        // dictionary encoder writes an array of alternating keys and values
        // for a non-String key — not the object the definition would
        // advertise. The key is resolved against the module's types before
        // it is accepted as the standard-library String.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct String: Codable, Hashable, Sendable {
                    var n: Int
                }

                struct P: Codable, Sendable {
                    var n: Int
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> [String: Int] { [:] }
            }
            """,
            expandedSource: """
            struct S {
                struct String: Codable, Hashable, Sendable {
                    var n: Int
                }

                struct P: Codable, Sendable {
                    var n: Int
                }
                static func f(_ params: P) async throws -> [String: Int] { [:] }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "a map key must be String",
                    line: 12, column: 48),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAMapKeyShadowedByAModuleRecordInParams() {
        // The same shadowed key at the params position: the handler's
        // Codable decoder expects the array encoding, while the bridge's
        // params validation reads the object the definition advertises.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct String: Codable, Hashable, Sendable {
                    var n: Int
                }

                @SlimBridgeMethod
                static func f(_ params: [String: Int]) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct String: Codable, Hashable, Sendable {
                    var n: Int
                }
                static func f(_ params: [String: Int]) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the params map must have String keys",
                    line: 8, column: 29),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAMapKeyShadowedByAModuleTypealias() {
        // A module-level typealias named String shadows the standard
        // library's for the key position too: the key is the aliased type,
        // and the macro cannot resolve what an alias names.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                typealias String = Int

                struct P: Codable, Sendable {
                    var n: Int
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> [String: Int] { [:] }
            }
            """,
            expandedSource: """
            struct S {
                typealias String = Int

                struct P: Codable, Sendable {
                    var n: Int
                }
                static func f(_ params: P) async throws -> [String: Int] { [:] }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "a map key must be String",
                    line: 10, column: 48),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAnAliasedRawValueInitializer() {
        // `typealias Code = String` + `init?(rawValue: Code)`: the custom
        // raw-value lookup is a witness the check must recognize through the
        // alias — resolved in the scope the alias is declared — or it accepts
        // raw values outside the cases the generated definition advertises.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                typealias Code = String

                enum Mode: String, Codable {
                    case a
                    case b

                    init?(rawValue: Code) {
                        self = .a
                    }
                }

                @SlimBridgeMethod
                static func f() async throws -> Mode { .a }
            }
            """,
            expandedSource: """
            struct S {
                typealias Code = String

                enum Mode: String, Codable {
                    case a
                    case b

                    init?(rawValue: Code) {
                        self = .a
                    }
                }
                static func f() async throws -> Mode { .a }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type Mode declares its own init(rawValue:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 9, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAQualifiedModuleAliasRawValueInitializer() {
        // `init?(rawValue: S.Code)` with `typealias Code = String` in the
        // module: the module-qualified spelling names the alias through the
        // module's own scope, and the custom lookup must be recognized — or
        // it decodes strings outside the cases the definition advertises.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                typealias Code = String

                enum Mode: String, Codable {
                    case a
                    case b

                    init?(rawValue: S.Code) {
                        self = .a
                    }
                }

                @SlimBridgeMethod
                static func f() async throws -> Mode { .a }
            }
            """,
            expandedSource: """
            struct S {
                typealias Code = String

                enum Mode: String, Codable {
                    case a
                    case b

                    init?(rawValue: S.Code) {
                        self = .a
                    }
                }
                static func f() async throws -> Mode { .a }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type Mode declares its own init(rawValue:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 9, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testAcceptsAnOverloadWhoseParameterTypeIsAShadowingAlias() {
        // `typealias Encoder = Int` inside the record shadows the protocol
        // name: `encode(to: Encoder)` is an unrelated overload (Swift still
        // synthesizes `encode(to: Swift.Encoder)`), and the bare spelling
        // must not be mistaken for the custom witness. The module expands
        // with its synthesized shape.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    typealias Encoder = Int

                    var value: Int

                    func encode(to value: Encoder) { }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    typealias Encoder = Int

                    var value: Int

                    func encode(to value: Encoder) { }
                }
                static func f(_ params: P) async throws -> Int { 1 }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"f\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/P\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"P\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"value\\":{\\"type\\":\\"integer\\"}},\\"required\\":[\\"value\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.f") { (params: P) async throws -> Int in
                            let invoke: (P) async throws -> Int = Self.f(_:)
                            return try await invoke(params)
                        }
                        installed.append("m.f")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testRefusesAWitnessThroughAModuleAliasTheRecordShadows() {
        // The module's WireEncoder names the protocol: its right-hand side
        // resolves in module scope, where the record's own Encoder alias is
        // out of sight. The witness through WireEncoder implements Encodable
        // even though the record shadows the name locally, and must be
        // recognized — the local shadowing ends where the module scope
        // begins.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                typealias WireEncoder = Encoder

                struct P: Codable, Sendable {
                    typealias Encoder = Int

                    var value: Int

                    func encode(to encoder: WireEncoder) throws { }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                typealias WireEncoder = Encoder

                struct P: Codable, Sendable {
                    typealias Encoder = Int

                    var value: Int

                    func encode(to encoder: WireEncoder) throws { }
                }
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type P declares its own encode(to:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 10, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testAcceptsAnOverloadWhoseParameterTypeIsALocalTypeShadowingAModuleAlias() {
        // The module's WireEncoder names the protocol, but the record's own
        // `struct WireEncoder` shadows the name in the record's scope: the
        // method takes the nested struct — an unrelated overload, since Swift
        // still synthesizes the Codable witness — and the lookup stops at the
        // local concrete declaration instead of following the module alias to
        // a false custom-codable diagnostic. The module expands.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                typealias WireEncoder = any Swift.Encoder

                struct P: Codable, Sendable {
                    struct WireEncoder {}

                    var value: Int

                    func encode(to _: WireEncoder) { }
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                typealias WireEncoder = any Swift.Encoder

                struct P: Codable, Sendable {
                    struct WireEncoder {}

                    var value: Int

                    func encode(to _: WireEncoder) { }
                }
                static func f(_ params: P) async throws -> Int { 1 }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"f\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/P\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"P\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"value\\":{\\"type\\":\\"integer\\"}},\\"required\\":[\\"value\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.f") { (params: P) async throws -> Int in
                            let invoke: (P) async throws -> Int = Self.f(_:)
                            return try await invoke(params)
                        }
                        installed.append("m.f")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testBindsAVariadicHandlerToTheVariadicFunctionType() {
        // The wire delivers exactly one params record, which the handler
        // forwards as the single variadic element. The binding references the
        // variadic function type: `(P...) -> Int` does not convert to the
        // non-variadic `(P) -> Int`, so dropping the ellipsis stops the app
        // build.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    var n: Int
                }

                @SlimBridgeMethod
                static func count(_ values: P...) -> Int { values.count }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    var n: Int
                }
                static func count(_ values: P...) -> Int { values.count }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"count\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/P\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"P\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"n\\":{\\"type\\":\\"integer\\"}},\\"required\\":[\\"n\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.count") { (params: P) async throws -> Int in
                            let invoke: (P...) -> Int = Self.count(_:)
                            return invoke(params)
                        }
                        installed.append("m.count")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testPreservesTheActorQualifierInTheHandlerBinding() {
        // A synchronous @MainActor method: the binding preserves the
        // qualifier in the function type — the unqualified synchronous type
        // loses the isolation and Swift 6 rejects the conversion (SE-0316) —
        // and the bridge's async closure awaits the isolating call.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    var n: Int
                }

                @MainActor
                @SlimBridgeMethod
                static func read(_ params: P) -> Int { params.n }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    var n: Int
                }

                @MainActor
                static func read(_ params: P) -> Int { params.n }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"read\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/P\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"P\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"n\\":{\\"type\\":\\"integer\\"}},\\"required\\":[\\"n\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.read") { (params: P) async throws -> Int in
                            let invoke: @MainActor (P) -> Int = Self.read(_:)
                            return await invoke(params)
                        }
                        installed.append("m.read")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testPreservesTheModuleTypeActorQualifierInTheHandlerBinding() {
        // @MainActor on the module type: the synchronous method inherits its
        // isolation, the binding preserves the qualifier in the function
        // type, and the metadata witnesses are `nonisolated` to satisfy the
        // protocol's non-isolated requirements (SE-0316 conformance
        // isolation rejects an isolated witness).
        assertMacroExpansion(
            """
            @MainActor
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    var n: Int
                }

                @SlimBridgeMethod
                static func read(_ params: P) -> Int { params.n }
            }
            """,
            expandedSource: """
            @MainActor
            struct S {
                struct P: Codable, Sendable {
                    var n: Int
                }
                static func read(_ params: P) -> Int { params.n }

                nonisolated static var moduleName: Swift.String {
                    "m"
                }

                nonisolated static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"read\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/P\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"P\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"n\\":{\\"type\\":\\"integer\\"}},\\"required\\":[\\"n\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.read") { (params: P) async throws -> Int in
                            let invoke: @MainActor (P) -> Int = Self.read(_:)
                            return await invoke(params)
                        }
                        installed.append("m.read")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testRefusesAConditionallyCompiledAvailableAttribute() {
        // `#if` may surround the availability attribute itself while the
        // declaration macro stays outside the block: the macro cannot
        // evaluate which branch is active, and the generated registration
        // would reference the handler unguarded on every configuration — the
        // build failure the direct-attribute diagnostic prevents. The scan
        // walks the attribute branches, so the fixture is refused with no
        // generated members.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                #if os(macOS)
                @available(macOS 26, *)
                #endif
                @SlimBridgeMethod
                static func read() -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                static func read() -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "@SlimBridgeMethod handlers cannot carry availability attributes: the generated registration references the handler from an availability-unchecked context, and the macro cannot compare the attribute with the app's deployment target — a restriction below it fails the build. Remove the attribute so the handler is available wherever the module is, or register the method by hand",
                    line: 4, column: 5),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAnAvailableHandler() {
        // The generated registration references the handler from an
        // availability-unchecked context, and the macro cannot compare the
        // attribute with the app's deployment target: a restriction below it
        // fails the build. Diagnose at the declaration rather than emit code
        // that may not compile.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                @available(macOS 26, *)
                @SlimBridgeMethod
                static func read() -> Int { 1 }
            }
            """,
            expandedSource: """
            struct S {
                @available(macOS 26, *)
                static func read() -> Int { 1 }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "@SlimBridgeMethod handlers cannot carry availability attributes: the generated registration references the handler from an availability-unchecked context, and the macro cannot compare the attribute with the app's deployment target — a restriction below it fails the build. Remove the attribute so the handler is available wherever the module is, or register the method by hand",
                    line: 3, column: 5),
            ],
            macros: expansionMacros()
        )
    }

    func testResolvesCanonicalQualifiedScalarSpellings() {
        // `Swift.Int` and `Swift.String` are the canonical scalar spellings:
        // module-qualified, so no typealias — at file scope or anywhere
        // outside the module, where the macro's view ends — can shadow them,
        // and the definition and the wire cannot disagree about them.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    var n: Swift.Int
                    var label: [Swift.String: Swift.Bool]
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Swift.String { "ok" }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    var n: Swift.Int
                    var label: [Swift.String: Swift.Bool]
                }
                static func f(_ params: P) async throws -> Swift.String { "ok" }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"f\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/P\\"},\\"result\\":{\\"type\\":\\"string\\"}}},\\"events\\":{},\\"$defs\\":{\\"P\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"n\\":{\\"type\\":\\"integer\\"},\\"label\\":{\\"type\\":\\"object\\",\\"additionalProperties\\":{\\"type\\":\\"boolean\\"}}},\\"required\\":[\\"n\\",\\"label\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.f") { (params: P) async throws -> Swift.String in
                            let invoke: (P) async throws -> Swift.String = Self.f(_:)
                            return try await invoke(params)
                        }
                        installed.append("m.f")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testGeneratesAnIdentityCheckForEachBareScalarSpelling() {
        // Every bare scalar spelling the definitions exposes gets a
        // compile-time identity check: the generated line assigns the name to
        // the standard library's metatype, so a file-scope typealias that
        // shadows the name — invisible to the macro, where the wire follows
        // the shadowed resolution while the definition still advertises the
        // scalar — fails the app's build instead of shipping a definition the
        // wire contradicts. The qualified spelling in the params record needs
        // no check: no alias can shadow a module-qualified name.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct P: Codable, Sendable {
                    var n: Swift.Int
                }

                @SlimBridgeMethod
                static func f(_ params: P) async throws -> Float { 1.5 }
            }
            """,
            expandedSource: """
            struct S {
                struct P: Codable, Sendable {
                    var n: Swift.Int
                }
                static func f(_ params: P) async throws -> Float { 1.5 }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"f\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/P\\"},\\"result\\":{\\"type\\":\\"number\\"}}},\\"events\\":{},\\"$defs\\":{\\"P\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"n\\":{\\"type\\":\\"integer\\"}},\\"required\\":[\\"n\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.f") { (params: P) async throws -> Float in
                            let invoke: (P) async throws -> Float = Self.f(_:)
                            return try await invoke(params)
                        }
                        installed.append("m.f")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Float.Type = Float.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    func testRefusesACanonicallyAmbiguousEnumRawValue() {
        // Swift's string equality is canonical equivalence: the precomposed
        // e-acute also matches the decomposed spelling (e plus a combining
        // acute), a JSON string the definition file does not list.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                enum E: String, Codable {
                    case acute = "é"
                }

                @SlimBridgeMethod
                static func f() async throws -> E { .acute }
            }
            """,
            expandedSource: """
            struct S {
                enum E: String, Codable {
                    case acute = "é"
                }
                static func f() async throws -> E { .acute }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the raw value of case acute must be the only spelling of its canonical equivalence class: Swift's string equality is canonical equivalence, so the handler would accept canonically equivalent strings the definition file does not list, and the macro cannot verify an exact-value Codable conformance declared outside the module (spec/method-definitions.md §8)",
                    line: 4, column: 14),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesADecomposedEnumRawValue() {
        // The same rule for the decomposed spelling of the same value: the
        // literal is e plus U+0301 COMBINING ACUTE ACCENT, whose canonical
        // equivalence class holds the precomposed character too.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                enum E: String, Codable {
                    case acute = "é"
                }

                @SlimBridgeMethod
                static func f() async throws -> E { .acute }
            }
            """,
            expandedSource: """
            struct S {
                enum E: String, Codable {
                    case acute = "é"
                }
                static func f() async throws -> E { .acute }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the raw value of case acute must be the only spelling of its canonical equivalence class: Swift's string equality is canonical equivalence, so the handler would accept canonically equivalent strings the definition file does not list, and the macro cannot verify an exact-value Codable conformance declared outside the module (spec/method-definitions.md §8)",
                    line: 4, column: 14),
            ],
            macros: expansionMacros()
        )
    }

    func testAcceptsACanonicallyUniqueNonASCIIRawValue() {
        // The diagnostic must not over-reach: a CJK city name has no
        // canonical decomposition, its equivalence class holds one spelling,
        // and the synthesized Codable matches it exactly.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                enum City: String, Codable {
                    case tokyo = "東京"
                }

                @SlimBridgeMethod
                static func f() async throws -> City { .tokyo }
            }
            """,
            expandedSource: """
            struct S {
                enum City: String, Codable {
                    case tokyo = "東京"
                }
                static func f() async throws -> City { .tokyo }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"f\\":{\\"result\\":{\\"$ref\\":\\"#/$defs/City\\"}}},\\"events\\":{},\\"$defs\\":{\\"City\\":{\\"type\\":\\"string\\",\\"enum\\":[\\"東京\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.f") { () async throws -> City in
                            let invoke: () async throws -> City = Self.f
                            return try await invoke()
                        }
                        installed.append("m.f")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }
            }
            """,
            macros: expansionMacros()
        )
    }

    // MARK: - Canonical spelling: alias spellings and mark reordering

    func testRefusesAKelvinSignAliasEnumRawValue() {
        // The equivalence class of "K" (U+004B) holds a second spelling:
        // U+212A KELVIN SIGN, whose canonical decomposition is "K" under both
        // NFC and NFD, so "K" passes the fixed-point check alone. Swift's
        // string equality is canonical equivalence, so the synthesized Codable
        // lookup accepts the wire string U+212A for the case while the
        // definition file lists only "K".
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                enum E: String, Codable {
                    case k = "K"
                }

                @SlimBridgeMethod
                static func f() async throws -> E { .k }
            }
            """,
            expandedSource: """
            struct S {
                enum E: String, Codable {
                    case k = "K"
                }
                static func f() async throws -> E { .k }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the raw value of case k must be the only spelling of its canonical equivalence class: Swift's string equality is canonical equivalence, so the handler would accept canonically equivalent strings the definition file does not list, and the macro cannot verify an exact-value Codable conformance declared outside the module (spec/method-definitions.md §8)",
                    line: 4, column: 14),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAnOhmSignAliasEnumRawValue() {
        // The same class for "Ω" (U+03A9 GREEK CAPITAL LETTER OMEGA):
        // U+2126 OHM SIGN has exactly that scalar as its canonical
        // decomposition, so the decoder accepts U+2126 for the case.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                enum E: String, Codable {
                    case omega = "Ω"
                }

                @SlimBridgeMethod
                static func f() async throws -> E { .omega }
            }
            """,
            expandedSource: """
            struct S {
                enum E: String, Codable {
                    case omega = "Ω"
                }
                static func f() async throws -> E { .omega }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the raw value of case omega must be the only spelling of its canonical equivalence class: Swift's string equality is canonical equivalence, so the handler would accept canonically equivalent strings the definition file does not list, and the macro cannot verify an exact-value Codable conformance declared outside the module (spec/method-definitions.md §8)",
                    line: 4, column: 14),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAReorderableMarkEnumRawValue() {
        // "x" + U+0323 COMBINING DOT BELOW + U+0302 COMBINING CIRCUMFLEX is
        // an NFC and NFD fixed point, but canonical ordering reorders
        // combining marks within their segment: the swapped spelling
        // "x" U+0302 U+0323 is a different string Swift considers equal, so
        // the decoder accepts it while the definition file lists only the
        // original order.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                enum E: String, Codable {
                    case marks = "x\u{0323}\u{0302}"
                }

                @SlimBridgeMethod
                static func f() async throws -> E { .marks }
            }
            """,
            expandedSource: """
            struct S {
                enum E: String, Codable {
                    case marks = "x\u{0323}\u{0302}"
                }
                static func f() async throws -> E { .marks }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the raw value of case marks must be the only spelling of its canonical equivalence class: Swift's string equality is canonical equivalence, so the handler would accept canonically equivalent strings the definition file does not list, and the macro cannot verify an exact-value Codable conformance declared outside the module (spec/method-definitions.md §8)",
                    line: 4, column: 14),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesANonComposableDecompositionEnumRawValue() {
        // U+05D0 HEBREW LETTER ALEF + U+05B7 HEBREW POINT PATAH is an NFC and
        // NFD fixed point, but U+FB2E HEBREW LETTER ALEF PAH HAS THAT PAIR AS
        // ITS CANONICAL DECOMPOSITION and NFC cannot compose the pair back
        // into a single scalar: the two strings are Swift-equal, so the
        // decoder accepts U+FB2E while the definition file lists only the
        // pair.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                enum E: String, Codable {
                    case pair = "\u{05D0}\u{05B7}"
                }

                @SlimBridgeMethod
                static func f() async throws -> E { .pair }
            }
            """,
            expandedSource: """
            struct S {
                enum E: String, Codable {
                    case pair = "\u{05D0}\u{05B7}"
                }
                static func f() async throws -> E { .pair }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "the raw value of case pair must be the only spelling of its canonical equivalence class: Swift's string equality is canonical equivalence, so the handler would accept canonically equivalent strings the definition file does not list, and the macro cannot verify an exact-value Codable conformance declared outside the module (spec/method-definitions.md §8)",
                    line: 4, column: 14),
            ],
            macros: expansionMacros()
        )
    }

    // MARK: - Custom coding on enums

    func testRefusesAnEnumWithCustomDecoding() {
        // The custom-codable rule the records follow applies to enums too:
        // the definition file describes the raw values, and an enum's own
        // init(from:) decides which wire strings select which case.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                enum E: String, Codable {
                    case first = "a"
                    init(from decoder: Decoder) throws { self = .first }
                }

                @SlimBridgeMethod
                static func f() async throws -> E { .first }
            }
            """,
            expandedSource: """
            struct S {
                enum E: String, Codable {
                    case first = "a"
                    init(from decoder: Decoder) throws { self = .first }
                }
                static func f() async throws -> E { .first }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type E declares its own init(from:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 5, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAnEnumWithCustomEncoding() {
        // The encode(to:) branch of the same rule for enums: custom encoding
        // can write values other than the case raw values the definition
        // file lists.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                enum E: String, Codable {
                    case first = "a"
                    func encode(to encoder: Encoder) throws {
                        try encoder.singleValueContainer().encode("b")
                    }
                }

                @SlimBridgeMethod
                static func f() async throws -> E { .first }
            }
            """,
            expandedSource: """
            struct S {
                enum E: String, Codable {
                    case first = "a"
                    func encode(to encoder: Encoder) throws {
                        try encoder.singleValueContainer().encode("b")
                    }
                }
                static func f() async throws -> E { .first }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type E declares its own encode(to:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 5, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesAnEnumWithCustomRawValueLookup() {
        // The synthesized conformance looks raw values up through
        // init(rawValue:), so a custom one of it decides the decoded wire
        // values exactly like a custom init(from:) would.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                enum E: String, Codable {
                    case first = "a"
                    init?(rawValue: String) { self = .first }
                }

                @SlimBridgeMethod
                static func f() async throws -> E { .first }
            }
            """,
            expandedSource: """
            struct S {
                enum E: String, Codable {
                    case first = "a"
                    init?(rawValue: String) { self = .first }
                }
                static func f() async throws -> E { .first }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type E declares its own init(rawValue:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 5, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesADecoderAppliedExistentially() {
        // `any Decoder` is the parameter type the Codable protocol names, so
        // the witness check accepts the spelled-out existential marker too.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct Wrapper: Codable, Sendable {
                    var value: Int
                    init(from decoder: any Decoder) throws {
                        value = 0
                    }
                }

                @SlimBridgeMethod
                static func f(_ params: Wrapper) async throws -> Int {
                    params.value
                }
            }
            """,
            expandedSource: """
            struct S {
                struct Wrapper: Codable, Sendable {
                    var value: Int
                    init(from decoder: any Decoder) throws {
                        value = 0
                    }
                }
                static func f(_ params: Wrapper) async throws -> Int {
                    params.value
                }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type Wrapper declares its own init(from:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 5, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesARecordWithAQualifiedDecoderWitness() {
        // `Swift.Decoder` is the same type as `Decoder` spelled with the
        // module qualification, so it witnesses the protocol requirement the
        // same way: a record declaring it as its own init(from:) does not
        // synthesize the conformance the definition file describes.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct Wrapper: Codable, Sendable {
                    var value: Int
                    init(from decoder: Swift.Decoder) throws {
                        value = 0
                    }
                }

                @SlimBridgeMethod
                static func f(_ params: Wrapper) async throws -> Int {
                    params.value
                }
            }
            """,
            expandedSource: """
            struct S {
                struct Wrapper: Codable, Sendable {
                    var value: Int
                    init(from decoder: Swift.Decoder) throws {
                        value = 0
                    }
                }
                static func f(_ params: Wrapper) async throws -> Int {
                    params.value
                }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type Wrapper declares its own init(from:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 5, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    func testRefusesARecordWithAQualifiedEncoderWitness() {
        // The encode side with both spellings combined: `any` and the `Swift.`
        // qualification. `any Swift.Encoder` is the protocol existential
        // `encode(to:)` names, so this record custom-codes too.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct Wrapper: Codable, Sendable {
                    var value: Int
                    func encode(to encoder: any Swift.Encoder) throws {
                        var container = encoder.singleValueContainer()
                        try container.encode(value)
                    }
                }

                @SlimBridgeMethod
                static func f(_ params: Wrapper) async throws -> Int {
                    params.value
                }
            }
            """,
            expandedSource: """
            struct S {
                struct Wrapper: Codable, Sendable {
                    var value: Int
                    func encode(to encoder: any Swift.Encoder) throws {
                        var container = encoder.singleValueContainer()
                        try container.encode(value)
                    }
                }
                static func f(_ params: Wrapper) async throws -> Int {
                    params.value
                }
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "type Wrapper declares its own encode(to:): the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe",
                    line: 5, column: 9),
            ],
            macros: expansionMacros()
        )
    }

    // MARK: - Coding-shaped overloads are not witnesses

    func testAcceptsARecordWithUnrelatedCodingShapedOverloads() {
        // `init(from: Int)` and `encode(to: Int)` are overloads, not Codable
        // witnesses: the parameter types are not Decoder and Encoder, so the
        // record still synthesizes both conformances and the module
        // generates. The macro cannot resolve a typealias, so only the
        // spelled-out protocol names count as the witness.
        assertMacroExpansion(
            """
            @SlimBridgeModule("m")
            struct S {
                struct Wrapper: Codable, Sendable {
                    var value: Int
                    init(from source: Int) {
                        value = source
                    }
                    func encode(to target: Int) {
                        value = target
                    }
                }

                @SlimBridgeMethod
                static func f(_ params: Wrapper) async throws -> Int {
                    params.value
                }
            }
            """,
            expandedSource: """
            struct S {
                struct Wrapper: Codable, Sendable {
                    var value: Int
                    init(from source: Int) {
                        value = source
                    }
                    func encode(to target: Int) {
                        value = target
                    }
                }
                static func f(_ params: Wrapper) async throws -> Int {
                    params.value
                }

                static var moduleName: Swift.String {
                    "m"
                }

                static var methodDefinitionJSON: Swift.String {
                    "{\\"format\\":1,\\"module\\":\\"m\\",\\"methods\\":{\\"f\\":{\\"params\\":{\\"$ref\\":\\"#/$defs/Wrapper\\"},\\"result\\":{\\"type\\":\\"integer\\"}}},\\"events\\":{},\\"$defs\\":{\\"Wrapper\\":{\\"type\\":\\"object\\",\\"properties\\":{\\"value\\":{\\"type\\":\\"integer\\"}},\\"required\\":[\\"value\\"]}}}"
                }

                @MainActor static func register(on bridge: SlimBridge.Bridge) throws {
                    var installed: [Swift.String] = []
                    do {
                        try bridge.register("m.f") { (params: Wrapper) async throws -> Int in
                            let invoke: (Wrapper) async throws -> Int = Self.f(_:)
                            return try await invoke(params)
                        }
                        installed.append("m.f")
                    } catch {
                        for name in installed {
                            bridge.unregister(name)
                        }
                        throw error
                    }
                }

                private static func verifyScalarSpelling() {
                    let _: Swift.Int.Type = Int.self
                }
            }
            """,
            macros: expansionMacros()
        )
    }
}
#endif
