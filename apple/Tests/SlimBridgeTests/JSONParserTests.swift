import XCTest
@testable import SlimBridge

final class JSONParserTests: XCTestCase {
    func testParsesEveryKindOfValue() throws {
        let value = try JSONParser.parse(#" { "a" : [1, -2.5e3, true, false, null, "x"], "b": {} , "c": [] } "#)
        XCTAssertEqual(value, [
            "a": [.number("1"), .number("-2.5e3"), true, false, .null, "x"],
            "b": .object([:]),
            "c": .array([]),
        ])
    }

    func testKeepsNumberText() throws {
        XCTAssertEqual(try JSONParser.parse("0.80"), .number("0.80"))
        XCTAssertEqual(try JSONParser.parse("12345678901234567890123"), .number("12345678901234567890123"))
        XCTAssertEqual(try JSONParser.parse("-0"), .number("-0"))
        XCTAssertEqual(try JSONParser.parse("1E+2"), .number("1E+2"))
    }

    func testUnescapesStrings() throws {
        XCTAssertEqual(try JSONParser.parse(#""a\"b\\c\/d\b\f\n\r\t""#), .string("a\"b\\c/d\u{08}\u{0C}\n\r\t"))
        XCTAssertEqual(try JSONParser.parse(#""\u00e9\u3042""#), .string("é\u{3042}"))
        XCTAssertEqual(try JSONParser.parse(#""\ud83d\ude00""#), .string("😀"))
        XCTAssertEqual(try JSONParser.parse(#""\ud83d""#), .string("\u{FFFD}"))
        XCTAssertEqual(try JSONParser.parse(#""\ud83dx""#), .string("\u{FFFD}x"))
        XCTAssertEqual(try JSONParser.parse(#""\ud83d\u0041""#), .string("\u{FFFD}A"))
        XCTAssertEqual(try JSONParser.parse("\"日本語\""), .string("日本語"))
    }

    func testRejectsInvalidJSON() {
        let invalid = [
            "", " ", "{", "}", "[1,]", "[1 2]", "{\"a\":1,}", "{\"a\" 1}", "{a:1}", "{\"a\":}",
            "01", "1.", ".5", "-", "+1", "1e", "1e+", "0x10", "NaN", "Infinity",
            "tru", "nul", "True", "'a'", "\"abc", "\"\\x\"", "\"\\u12\"", "\"\\u12G4\"",
            "\"a\u{01}b\"", "\"a\nb\"", "1 2", "{} {}", "[1]]", "/* */ 1",
        ]
        for text in invalid {
            XCTAssertThrowsError(try JSONParser.parse(text), "accepted \(text.debugDescription)") { error in
                guard case .syntax = error as? JSONParseError else {
                    return XCTFail("unexpected error \(error) for \(text.debugDescription)")
                }
            }
        }
    }

    func testDetectsDuplicateMembersAtAnyDepth() {
        let texts = [
            #"{"a":1,"a":2}"#,
            #"{"a":1,"b":{"c":1,"c":1}}"#,
            #"{"a":[{"x":null,"x":null}]}"#,
            #"[[{"k":1,"k":1}]]"#,
        ]
        for text in texts {
            XCTAssertThrowsError(try JSONParser.parse(text), "accepted \(text)") { error in
                guard case .duplicateMember = error as? JSONParseError else {
                    return XCTFail("unexpected error \(error) for \(text)")
                }
            }
        }
    }

    func testInvalidJSONWithADuplicateMemberIsASyntaxError() {
        // Spec §11 checks "not valid JSON" before duplicate members.
        for text in [#"{"a":1,"a":2"#, #"{"a":1,"a":2} x"#, #"[{"a":1,"a":2},]"#] {
            XCTAssertThrowsError(try JSONParser.parse(text), "accepted \(text)") { error in
                guard case .syntax = error as? JSONParseError else {
                    return XCTFail("unexpected error \(error) for \(text)")
                }
            }
        }
    }

    func testComparesMemberNamesAfterUnescaping() {
        XCTAssertThrowsError(try JSONParser.parse(#"{"a":1,"\u0061":2}"#)) { error in
            XCTAssertEqual(error as? JSONParseError, .duplicateMember(name: "a"))
        }
        // The same name in different objects is not a duplicate.
        XCTAssertNoThrow(try JSONParser.parse(#"{"a":{"a":1},"b":{"a":2}}"#))
        // Names are case-sensitive.
        XCTAssertNoThrow(try JSONParser.parse(#"{"a":1,"A":2}"#))
    }

    func testCanonicallyEquivalentNamesAreDistinct() throws {
        // U+00E9 and U+0065 U+0301 are equal as Swift Strings, but distinct
        // JSON names, as in JavaScript.
        let value = try JSONParser.parse(#"{"\u00e9":1,"e\u0301":2}"#)
        guard case .object(let members) = value else { return XCTFail("not an object") }
        XCTAssertEqual(members.count, 2)
        XCTAssertEqual(members[JSONValue.Key("\u{E9}")], .number("1"))
        XCTAssertEqual(members[JSONValue.Key("e\u{301}")], .number("2"))
        XCTAssertEqual(value.jsonText, "{\"e\u{301}\":2,\"\u{E9}\":1}")
        XCTAssertThrowsError(try JSONParser.parse(#"{"\u00e9":1,"é":2}"#)) { error in
            XCTAssertEqual(error as? JSONParseError, .duplicateMember(name: "\u{E9}"))
        }
    }

    func testNamesThatDifferOnlyInALoneSurrogateAreDistinct() throws {
        // JavaScript keeps "\ud800" and "\ufffd" as distinct names, although
        // a Swift `String` shows both as U+FFFD.
        let value = try JSONParser.parse(#"{"\ud800":1,"\ufffd":2}"#)
        guard case .object(let members) = value else { return XCTFail("not an object") }
        XCTAssertEqual(members.count, 2)
        XCTAssertEqual(members[JSONValue.Key("\u{FFFD}")], .number("2"))
        XCTAssertEqual(members.keys.map(\.name), ["\u{FFFD}", "\u{FFFD}"])
        // The lone surrogate is written back as an escape, so the text
        // parses to the same value.
        XCTAssertEqual(value.jsonText, "{\"\\ud800\":1,\"\u{FFFD}\":2}")
        XCTAssertEqual(try JSONParser.parse(value.jsonText), value)
        XCTAssertEqual(value.jsonTextReplacingLoneSurrogates, "{\"\u{FFFD}\":1,\"\u{FFFD}\":2}")

        // The same lone surrogate twice is still a duplicate.
        XCTAssertThrowsError(try JSONParser.parse(#"{"\ud800":1,"\uD800":2}"#)) { error in
            XCTAssertEqual(error as? JSONParseError, .duplicateMember(name: "\u{FFFD}"))
        }
        // A pair of escapes is the same name as the character itself.
        XCTAssertThrowsError(try JSONParser.parse("{\"\\ud83d\\ude00\":1,\"😀\":2}")) { error in
            XCTAssertEqual(error as? JSONParseError, .duplicateMember(name: "😀"))
        }
    }

    func testReadsIntegersByValue() {
        let integers: [(String, Int32)] = [
            ("1", 1), ("1.0", 1), ("1e0", 1), ("10E-1", 1), ("0.1e1", 1), ("-0", 0), ("0e999999999999", 0),
            ("2147483647", .max), ("-2147483648", .min), ("-2.147483648e9", .min), ("21474836.47e2", .max),
        ]
        for (text, expected) in integers {
            XCTAssertEqual(JSONValue.exactInt32(text), expected, text)
        }
        let others = ["1.5", "2147483648", "-2147483649", "2.147483648e9", "1e-1", "1e999999999999", "1e10", "x", "", "01", "1."]
        for text in others {
            XCTAssertNil(JSONValue.exactInt32(text), text)
        }
    }

    func testLimitsTheDepth() throws {
        // Spec §10: implementations MUST accept at least 512 levels.
        XCTAssertGreaterThanOrEqual(JSONParser.maxDepth, 512)
        let ok = String(repeating: "[", count: JSONParser.maxDepth) + String(repeating: "]", count: JSONParser.maxDepth)
        XCTAssertNoThrow(try JSONParser.parse(ok))
        let deep = "[" + ok + "]"
        XCTAssertThrowsError(try JSONParser.parse(deep)) { error in
            XCTAssertEqual(error as? JSONParseError, .tooDeep)
        }
        let deepObjects = String(repeating: #"{"a":"#, count: JSONParser.maxDepth + 1) + "1" + String(repeating: "}", count: JSONParser.maxDepth + 1)
        XCTAssertThrowsError(try JSONParser.parse(deepObjects)) { error in
            XCTAssertEqual(error as? JSONParseError, .tooDeep)
        }
    }

    func testCountsTheDepthOfTextWithoutParsing() {
        // The sending-side check of spec §10.1 counts levels the way `parse`
        // does: each `{` and `[` outside a string is one level.
        XCTAssertFalse(JSONParser.exceedsNestingDepth("1"))
        XCTAssertFalse(JSONParser.exceedsNestingDepth(#"{"a":[1,null,"x"],"b":{}}"#))
        let atLimit = String(repeating: "[", count: JSONParser.maxDepth) + String(repeating: "]", count: JSONParser.maxDepth)
        XCTAssertFalse(JSONParser.exceedsNestingDepth(atLimit))
        XCTAssertTrue(JSONParser.exceedsNestingDepth("[" + atLimit + "]"))
        let objectsAtLimit = String(repeating: #"{"a":"#, count: JSONParser.maxDepth) + "1" + String(repeating: "}", count: JSONParser.maxDepth)
        XCTAssertFalse(JSONParser.exceedsNestingDepth(objectsAtLimit))
        XCTAssertTrue(JSONParser.exceedsNestingDepth("{" + objectsAtLimit + "}"))
        // Brackets inside a string are not levels.
        let inString = "[\"" + String(repeating: "[", count: JSONParser.maxDepth + 1) + "\"]"
        XCTAssertFalse(JSONParser.exceedsNestingDepth(inString))
        // An escaped quote does not end the string, so the brackets after it
        // stay inside it. The JSON text starts: ["\" then the brackets.
        let afterEscapedQuote = "[\"" + "\\\"" + String(repeating: "[", count: JSONParser.maxDepth + 1)
        XCTAssertFalse(JSONParser.exceedsNestingDepth(afterEscapedQuote))
    }

    func testWritesJSONText() throws {
        let value: JSONValue = ["b": [1, "x\"\n\u{01}"], "a": .null, "c": true]
        XCTAssertEqual(value.jsonText, #"{"a":null,"b":[1,"x\"\n\u0001"],"c":true}"#)
        XCTAssertEqual(try JSONParser.parse(value.jsonText), value)
    }

    func testWritesNestedAndEmptyContainers() throws {
        let value = try JSONParser.parse(#"{"b":{},"a":[[],{},[1,[2,{"k":[3],"j":null}]]]}"#)
        XCTAssertEqual(value.jsonText, #"{"a":[[],{},[1,[2,{"j":null,"k":[3]}]]],"b":{}}"#)
        XCTAssertTrue(value.hasValidNumbers)
        let badNumber = JSONValue.array([.number("1"), .object(["k": .array([.number("01")])])])
        XCTAssertFalse(badNumber.hasValidNumbers)
    }

    @MainActor
    func testWritesAValueNestedAtTheLimitOffTheMainThread() async throws {
        // Handler results are checked and written off the main actor, on
        // threads with small stacks: neither may take one call per level.
        // Messages are parsed on the main actor, as the bridge does, and the
        // test keeps the value, so it is also released there.
        let text = String(repeating: "[", count: JSONParser.maxDepth) + "1.5" + String(repeating: "]", count: JSONParser.maxDepth)
        let value = try JSONParser.parse(text)
        let (written, valid) = await Task.detached { (value.jsonText, value.hasValidNumbers) }.value
        XCTAssertEqual(written, text)
        XCTAssertTrue(valid)
    }

    @MainActor
    func testChecksAValueNestedAtTheLimitForNameCollisionsOffTheMainThread() async throws {
        // Typed handler params get the same check off the main actor: the
        // collision walk may not take one call per level either.
        let text = String(repeating: "[", count: JSONParser.maxDepth) + "1" + String(repeating: "]", count: JSONParser.maxDepth)
        let value = try JSONParser.parse(text)
        let path = await Task.detached { value.firstNameCollisionPath() }.value
        XCTAssertNil(path)
    }

    @MainActor
    func testChecksAValueThatIsDeepAndWideOffTheMainThread() async throws {
        // A container that is both deep and wide must not make the walk hold
        // a path per pending child: 128 object levels, each with 63 wide
        // members beside the one that continues the chain, checked off the
        // main actor, with no collision to find.
        var value: JSONValue = .number("1")
        for level in 0..<128 {
            var members: [JSONValue.Key: JSONValue] = ["next": value]
            for member in 1..<64 {
                members[JSONValue.Key("m\(level)_\(member)")] = .number("1")
            }
            value = .object(members)
        }
        let path = await Task.detached { value.firstNameCollisionPath() }.value
        XCTAssertNil(path)
    }

    func testCodableRoundTrip() throws {
        let value: JSONValue = ["n": 3, "f": .number("0.5"), "s": "x", "a": [true, .null], "o": ["k": "v"]]
        let data = try JSONEncoder().encode(value)
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: data), value)
    }
}
