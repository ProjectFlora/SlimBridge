//
// File-scope shadowing of a scalar name: a top-level typealias applies
// throughout the file — and, as a two-file probe of the toolchain shows,
// throughout the module — so the bare `Float` below resolves to
// `Swift.String` everywhere in the test target. A macro only sees the
// declaration it is attached to, so the shadow is invisible at expansion
// time: no check inside the macro can rule it out. The module spells its
// wire types with the canonical `Swift.` qualification instead, which no
// alias can shadow, so the definition and the wire agree. `Float` is the
// shadowed name because no other test references it.
//

import Foundation
import SlimBridgeMacros
import XCTest
@testable import SlimBridge

typealias Float = Swift.String

/// A module whose wire types use the canonical `Swift.` qualification under
/// the file-scope shadow above: the definition names the integer params
/// member and the number result, and the wire agrees with both —
/// `Swift.Float` is the standard library's Float, immune to the alias that
/// makes the bare `Float` a String.
@SlimBridgeModule("scalarrow")
struct ScalarShadowModule: SlimBridgeModule {
    struct EchoParams: Codable, Sendable {
        var n: Swift.Int
    }

    @SlimBridgeMethod
    static func read(_ params: EchoParams) -> Swift.Float {
        Swift.Float(params.n)
    }
}

final class MacroScalarShadowTests: XCTestCase {
    @MainActor
    func testCanonicalScalarSpellingsAgreeWithTheWireUnderFileScopeShadowing() async throws {
        // The compiled fixture is the point: under the file-scope
        // `typealias Float = Swift.String`, the module's canonical spellings
        // are the only ones the definition can describe consistently. The
        // definition names the integer params member and the number result;
        // the reply matches both.
        XCTAssertEqual(
            ScalarShadowModule.methodDefinitionJSON,
            ##"{"format":1,"module":"scalarrow","methods":{"read":{"params":{"$ref":"#/$defs/EchoParams"},"result":{"type":"number"}}},"events":{},"$defs":{"EchoParams":{"type":"object","properties":{"n":{"type":"integer"}},"required":["n"]}}}"##)

        let bridge = Bridge()
        let origin = WebOrigin(parsing: "https://example.com")
        try bridge.setAllowedOrigins(.origins(["https://example.com"]), forModule: "scalarrow")
        try bridge.setDeliveryAllowedOrigins(.anyOrigin)
        let hello = await bridge.core.receive(
            #"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#,
            isMainFrame: true, origin: origin)
        XCTAssertEqual(hello, #"{"id":"js-0","result":{"version":1}}"#)
        try ScalarShadowModule.register(on: bridge)

        let reply = await bridge.core.receive(
            #"{"id":"1","method":"scalarrow.read","params":{"n":2}}"#,
            isMainFrame: true, origin: origin)
        XCTAssertNotNil(reply)
        let parsed = try JSONParser.parse(reply ?? "")
        XCTAssertEqual(parsed, ["id": "1", "result": 2])
    }
}