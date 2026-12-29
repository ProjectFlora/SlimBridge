import Foundation
import XCTest
@testable import SlimBridge

/// Fuzzes the inbound path with malformed messages (docs/threat-model.md,
/// "Fuzzing"): the spec's example messages, mutated by a seeded generator, so
/// a run is deterministic and a failure names the input that caused it.
/// `SLIMBRIDGE_FUZZ_ITERATIONS` sets the number of inputs of each test, and
/// `SLIMBRIDGE_FUZZ_SEED` the seed.
final class MessageFuzzTests: XCTestCase {
    private static func setting(_ name: String, _ fallback: Int) -> Int {
        ProcessInfo.processInfo.environment[name].flatMap { Int($0) } ?? fallback
    }

    private let iterations = MessageFuzzTests.setting("SLIMBRIDGE_FUZZ_ITERATIONS", 5_000)
    private let seed = MessageFuzzTests.setting("SLIMBRIDGE_FUZZ_SEED", 57)

    /// The SplitMix64 generator: the standard library's own cannot be seeded.
    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var mixed = state
            mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
            return mixed ^ (mixed >> 31)
        }
    }

    /// The mutated texts of a corpus, the same for the same seed. It works on
    /// Unicode scalars, so that a mutation can split a grapheme cluster.
    private struct Inputs {
        private var generator: SeededGenerator
        private let corpus: [[Unicode.Scalar]]
        private let tokens: [[Unicode.Scalar]]

        init(seed: Int, corpus: [String], tokens: [String]) {
            generator = SeededGenerator(state: UInt64(bitPattern: Int64(seed)))
            self.corpus = corpus.map { Array($0.unicodeScalars) }
            self.tokens = tokens.map { Array($0.unicodeScalars) }
        }

        mutating func next() -> String {
            var text = corpus.randomElement(using: &generator)!
            for _ in 0...Int.random(in: 0..<4, using: &generator) {
                let start = Int.random(in: 0...text.count, using: &generator)
                let end = min(text.count, start + Int.random(in: 0..<12, using: &generator))
                switch Int.random(in: 0..<5, using: &generator) {
                case 0: text.removeSubrange(start..<end)
                case 1: text.insert(contentsOf: tokens.randomElement(using: &generator)!, at: start)
                case 2: text.replaceSubrange(start..<end, with: tokens.randomElement(using: &generator)!)
                case 3: text = Array(text[..<end]) + Array(text[start...])
                default:
                    let other = corpus.randomElement(using: &generator)!
                    text = Array(text[..<start]) + Array(other[Int.random(in: 0...other.count, using: &generator)...])
                }
            }
            var result = String.UnicodeScalarView()
            result.append(contentsOf: text)
            return String(result)
        }
    }

    /// Texts that parsers and validators commonly get wrong.
    private static let tokens = [
        "{", "}", "[", "]", ":", ",", "\"", "\\", "\\u", "\\ud800", "\\udc00", "\\u0000", "\0", "\n", "\r\n", "\u{2028}",
        "\u{FEFF}", "\u{301}", "😀", "null", "true", "false", "-", "-0", "01", "1.", "1e", "1e999999999", "1e-999999999",
        String(repeating: "9", count: 400), #""id":"js-1","#, #""id":1,"#, #""method":"device.echo","#,
        #""method":"slimbridge.hello","#, #""method":"slimbridge.ready","#, #""event":"slimbridge.ready","#,
        #""event":"a.b","#, #""params":[],"#, #""params":{},"#, #""result":null,"#,
        #""error":{"code":1,"message":""},"#, #""versions":[1]"#, #""__proto__":{},"#,
        String(repeating: "[", count: 600), String(repeating: #"{"a":"#, count: 600),
    ]

    private func messages(seed: Int) throws -> Inputs {
        let examples = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SlimBridgeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // apple
            .deletingLastPathComponent() // repository root
            .appendingPathComponent("spec/examples")
        var corpus: [String] = []
        for folder in ["valid", "invalid", "handshake/valid", "handshake/invalid"] {
            let directory = examples.appendingPathComponent(folder)
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .filter { $0.hasSuffix(".json") }
                .sorted()
            XCTAssertFalse(files.isEmpty, folder)
            for file in files {
                corpus.append(try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8))
            }
        }
        // Requests that reach a handler.
        corpus.append(#"{"id":"js-1","method":"device.echo","params":{"a":[1,{"b":"c"}],"d":null}}"#)
        corpus.append(#"{"id":"js-2","method":"device.fail"}"#)
        return Inputs(seed: seed, corpus: corpus, tokens: Self.tokens)
    }

    /// The members written in the valid JSON `text`: its colons outside strings.
    private func countWrittenMembers(_ text: String) -> Int {
        var count = 0
        var inString = false
        var escaped = false
        for byte in text.utf8 {
            if escaped {
                escaped = false
            } else if inString, byte == UInt8(ascii: "\\") {
                escaped = true
            } else if byte == UInt8(ascii: "\"") {
                inString.toggle()
            } else if !inString, byte == UInt8(ascii: ":") {
                count += 1
            }
        }
        return count
    }

    private func countMembers(_ value: JSONValue) -> Int {
        switch value {
        case .object(let members): members.count + members.values.reduce(0) { $0 + countMembers($1) }
        case .array(let elements): elements.reduce(0) { $0 + countMembers($1) }
        default: 0
        }
    }

    func testTheParserKeepsEveryMemberOrRefusesTheText() throws {
        var inputs = try messages(seed: seed)
        var accepted = 0, syntax = 0, duplicate = 0, tooDeep = 0
        for index in 0..<iterations {
            let text = inputs.next()
            let value: JSONValue
            do {
                value = try JSONParser.parse(text)
            } catch let error as JSONParseError {
                switch error {
                case .syntax: syntax += 1
                case .duplicateMember: duplicate += 1
                case .tooDeep: tooDeep += 1
                }
                continue
            }
            accepted += 1
            XCTAssertEqual(countMembers(value), countWrittenMembers(text), "input \(index): \(text.debugDescription)")
        }
        // The inputs reach every outcome.
        for count in [accepted, syntax, duplicate, tooDeep] { XCTAssertGreaterThan(count, 0) }
    }

    /// How often the app's handlers ran.
    @MainActor
    private final class HandlerCalls {
        var total = 0
    }

    @MainActor
    func testTheCoreSurvivesMalformedMessagesAndAnswersOnlyRequests() async throws {
        struct SecretError: Error {
            let detail = "secret detail"
        }

        let allowed = WebOrigin(parsing: "https://app.example")
        let other = WebOrigin(parsing: "https://other.example")
        let core = BridgeCore(maxMessageSize: 1_048_576, onDiagnostic: nil)
        try core.setAllowedOrigins(.origins(["https://app.example"]), forModule: "device")
        let calls = HandlerCalls()
        try core.register("device.echo") { params in
            await MainActor.run { calls.total += 1 }
            return (params ?? .object([:])).jsonText
        }
        try core.register("device.fail") { _ in
            await MainActor.run { calls.total += 1 }
            throw SecretError()
        }
        let hello = await core.receive(
            #"{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"#, isMainFrame: true, origin: allowed)
        XCTAssertNotNil(hello)

        var inputs = try messages(seed: seed + 1)
        for index in 0..<iterations {
            let text = inputs.next()
            let name = "input \(index): \(text.debugDescription)"

            // Neither an origin that is not allowed nor a subframe reaches a
            // handler.
            let before = calls.total
            for (origin, isMainFrame) in [(other, true), (allowed, false)] {
                let answer = try checkedAnswer(
                    await core.receive(text, isMainFrame: isMainFrame, origin: origin), to: text, name)
                if answer?["result"] != nil {
                    XCTAssertTrue(isMainFrame && text.contains("slimbridge.hello"), name)
                }
            }
            XCTAssertEqual(calls.total, before, name)

            _ = try checkedAnswer(await core.receive(text, isMainFrame: true, origin: allowed), to: text, name)
        }
        // The inputs reach a handler, so the check above means something.
        XCTAssertGreaterThan(calls.total, 0)

        let probe = await core.receive(
            #"{"id":"probe","method":"device.echo","params":{"alive":true}}"#, isMainFrame: true, origin: allowed)
        XCTAssertEqual(probe, #"{"id":"probe","result":{"alive":true}}"#)
    }

    /// Checks that `reply` answers a request, with its ID, and without a
    /// handler's error text, and returns its members.
    private func checkedAnswer(_ reply: String?, to text: String, _ name: String) throws -> [JSONValue.Key: JSONValue]? {
        guard let reply else { return nil }
        XCTAssertFalse(reply.contains("secret detail"), name)
        guard case .object(let answer) = try JSONParser.parse(reply),
              case .object(let request) = try JSONParser.parse(text) else {
            XCTFail(name)
            return nil
        }
        XCTAssertNotEqual(answer["result"] != nil, answer["error"] != nil, name)
        XCTAssertNil(answer["method"], name)
        XCTAssertNil(answer["event"], name)
        XCTAssertNotNil(request["method"], name)
        XCTAssertEqual(answer["id"], request["id"], name)
        return answer
    }

    func testAnOriginIsReadTheSameWayFromItsOwnText() {
        var inputs = Inputs(
            seed: seed + 2,
            corpus: [
                "https://app.example", "https://app.example:8443/", "http://127.0.0.1:80", "http://0x7f.1", "app://Local/",
                "https://[2001:db8::1]:443", "https://[::ffff:192.0.2.1]", "https://user:pass@app.example/a?b#c", "null",
                "data:text/html,a", "blob:https://app.example/1",
            ],
            tokens: [
                ":", "/", "//", "://", "@", "?", "#", "\\", "[", "]", ".", "..", "::", "%", "%00", "\0", " ", "0", "0x",
                "256", "65536", ":0", "*", "é", "\u{3002}", "https", "file",
            ])
        var accepted = 0
        for index in 0..<iterations {
            let text = inputs.next()
            guard let origin = WebOrigin(parsing: text) else { continue }
            accepted += 1
            XCTAssertEqual(WebOrigin(parsing: origin.description), origin, "input \(index): \(text.debugDescription)")
        }
        XCTAssertGreaterThan(accepted, 0)
    }
}
