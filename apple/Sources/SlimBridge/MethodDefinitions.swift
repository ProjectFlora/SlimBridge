//
// The module-declaration API of the Swift macros (issue #54): the two members
// `@SlimBridgeModule` generates on the type it decorates, and the writer that
// emits the module's method definition file (spec/method-definitions.md).
//

import Foundation

/// A type that declares a bridge module with the `@SlimBridgeModule` macro.
///
/// The macro generates both requirements as members of the type it is
/// attached to, so the type only declares the conformance:
///
/// ```swift
/// @SlimBridgeModule("math")
/// struct Math: SlimBridgeModule {
///     // ...
/// }
/// ```
///
/// The generated `register(on:)` and the typed event emit helpers are the
/// module's API towards a ``Bridge``; ``writeMethodDefinitions(to:)`` emits
/// the file the TypeScript generator (issue #56) reads.
public protocol SlimBridgeModule {
    /// The module name: the first segment of the method and event names the
    /// module defines, one lowerCamelCase segment, never `slimbridge`
    /// (spec §8 of the protocol, §3 of the method definition format).
    static var moduleName: String { get }
    /// The method definition file of the module, as JSON text in format 1
    /// (spec/method-definitions.md).
    static var methodDefinitionJSON: String { get }
}

extension SlimBridgeModule {
    /// Writes the module's method definition file as `{moduleName}.json` into
    /// `directory`, creating the directory when it does not exist and
    /// replacing a file of the same name.
    ///
    /// A macro cannot write files: expansion is a pure syntax transformation
    /// whose results the compiler caches. Call this from a build step or a
    /// test of the app that declares the module, and keep the written files in
    /// the definitions directory the TypeScript generator reads (spec §10 of
    /// the method definition format).
    ///
    /// - Throws: ``BridgeRegistrationError/invalidModule(_:)`` when
    ///   `moduleName` is not one lowerCamelCase segment,
    ///   ``BridgeRegistrationError/reservedName(_:)`` for `slimbridge`, and
    ///   the file system's own error when the file cannot be written.
    public static func writeMethodDefinitions(to directory: URL) throws {
        guard ProtocolRules.isValidModuleName(moduleName) else {
            throw BridgeRegistrationError.invalidModule(moduleName)
        }
        // `slimbridge.` is the reserved prefix of the protocol's own module
        // names; a whole module named `slimbridge` is reserved the same way.
        guard moduleName != "slimbridge" else {
            throw BridgeRegistrationError.reservedName(moduleName)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(moduleName + ".json")
        try Data(methodDefinitionJSON.utf8).write(to: file, options: [.atomic])
    }
}