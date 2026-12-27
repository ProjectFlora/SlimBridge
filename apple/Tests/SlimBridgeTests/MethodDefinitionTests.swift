import Foundation
import XCTest
@testable import SlimBridge

/// The module-declaration API of issue #54: ``JSONValue/encode(_:)``, which
/// the generated emit helpers turn event payloads with, and
/// ``SlimBridgeModule/writeMethodDefinitions(to:)``, which writes the module's
/// method definition file.
final class MethodDefinitionTests: XCTestCase {
    // MARK: JSONValue.encode

    private struct Payload: Encodable {
        var name: String
        var count: Int
        var note: String?
        var tags: [String]
        var labels: [String: Double]
    }

    func testEncodeWritesTheValueAsJSON() throws {
        let value = try JSONValue.encode(Payload(
            name: "a/b", count: 3, note: nil,
            tags: ["x", "y"], labels: ["k": 1.5]))
        // The nil member is absent, the slashes are not escaped, and the
        // numbers keep the text `JSONEncoder` wrote.
        XCTAssertEqual(value, [
            "name": "a/b",
            "count": 3,
            "tags": ["x", "y"],
            "labels": ["k": 1.5],
        ])
    }

    private struct Throwing: Encodable {
        func encode(to encoder: Encoder) throws {
            throw BridgeError(code: ErrorCode.invalidParams, message: "no")
        }
    }

    func testEncodeOfAnUnencodableValueIsAnInternalError() {
        XCTAssertThrowsError(try JSONValue.encode(Throwing())) { error in
            XCTAssertEqual(
                error as? BridgeError,
                BridgeError(code: ErrorCode.internalError, message: "Could not encode the value as JSON"))
        }
    }

    // MARK: writeMethodDefinitions

    private struct TestModule: SlimBridgeModule {
        static var moduleName: String { "testModule" }
        static var methodDefinitionJSON: String {
            #"{"format":1,"module":"testModule","methods":{},"events":{}}"#
        }
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SlimBridgeMethodDefinitionTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    func testWriteMethodDefinitionsCreatesTheDirectoryAndWritesTheModuleFile() throws {
        let directory = try makeTemporaryDirectory().appendingPathComponent("slimbridge", isDirectory: true)
        try TestModule.writeMethodDefinitions(to: directory)
        let file = directory.appendingPathComponent("testModule.json")
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertEqual(text, TestModule.methodDefinitionJSON)
    }

    func testWriteMethodDefinitionsReplacesAnExistingFile() throws {
        struct OtherModule: SlimBridgeModule {
            static var moduleName: String { "testModule" }
            static var methodDefinitionJSON: String { #"{"format":1,"module":"testModule"}"# }
        }
        let directory = try makeTemporaryDirectory()
        try TestModule.writeMethodDefinitions(to: directory)
        try OtherModule.writeMethodDefinitions(to: directory)
        let file = directory.appendingPathComponent("testModule.json")
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertEqual(text, OtherModule.methodDefinitionJSON)
    }

    func testWriteMethodDefinitionsRefusesAnInvalidModuleName() throws {
        struct BadModule: SlimBridgeModule {
            static var moduleName: String { "NotValid" }
            static var methodDefinitionJSON: String { "{}" }
        }
        let directory = try makeTemporaryDirectory()
        XCTAssertThrowsError(try BadModule.writeMethodDefinitions(to: directory)) { error in
            XCTAssertEqual(error as? BridgeRegistrationError, .invalidModule("NotValid"))
        }
        // The refusal comes before any write: no directory was created.
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testWriteMethodDefinitionsRefusesTheReservedModule() throws {
        struct ReservedModule: SlimBridgeModule {
            static var moduleName: String { "slimbridge" }
            static var methodDefinitionJSON: String { "{}" }
        }
        XCTAssertThrowsError(try ReservedModule.writeMethodDefinitions(to: try makeTemporaryDirectory())) { error in
            XCTAssertEqual(error as? BridgeRegistrationError, .reservedName("slimbridge"))
        }
    }
}