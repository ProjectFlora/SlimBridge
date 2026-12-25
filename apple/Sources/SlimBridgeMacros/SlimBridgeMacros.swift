//
// The declaration macros of issue #54, as an app sees them: the attributes
// `import SlimBridgeMacros` brings in, each wired to its implementation type
// in the `SlimBridgeMacroImplementation` module. The declarations live in
// their own target so that an app which declares no module with macros never
// builds swift-syntax.
//

/// Declares the type as a bridge module named `name` (spec §8 of the protocol:
/// one lowerCamelCase segment, never `slimbridge`).
///
/// The macro adds three kinds of member to the type:
///
/// - `register(on:)`, which registers every `@SlimBridgeMethod` function as
///   a `name.member` handler of the `Bridge`, decoding the `Codable` params
///   and encoding the `Codable` result as the typed `register` overloads do;
/// - a typed `emit…(on:_:)` helper per `@SlimBridgeEvent` declaration;
/// - `moduleName` and `methodDefinitionJSON`, the two witnesses of
///   ``SlimBridgeModule``, whose `writeMethodDefinitions(to:)` writes the
///   module's method definition file (spec/method-definitions.md).
///
/// The methods, events, and the types they use must be declared inside the
/// module type: a macro only sees the declaration it is attached to. Methods
/// and events must be `static` functions: the generated handler is a
/// `@Sendable` closure and captures no instance.
///
/// ```swift
/// @SlimBridgeModule("math")
/// struct Math: SlimBridgeModule {
///     struct AddParams: Codable, Sendable { var a: Int; var b: Int }
///
///     @SlimBridgeMethod
///     static func add(_ params: AddParams) async throws -> Int { params.a + params.b }
/// }
///
/// try Math.register(on: bridge)
/// ```
@attached(member, names: arbitrary)
public macro SlimBridgeModule(_ name: String) =
  #externalMacro(module: "SlimBridgeMacroImplementation", type: "SlimBridgeModuleMacro")

/// Marks a `static` function of a ``SlimBridgeModule(_:)`` type as a bridge
/// method, registered as `module.functionName` (or `module.name` when the
/// attribute names one).
///
/// The function takes no parameters or exactly one `Codable` params value, and
/// returns a `Codable` result or nothing. Its declaration is the handler: the
/// macro generates the registration around it and never calls it itself.
///
/// The macro expands to nothing; the module macro generates the code.
@attached(peer)
public macro SlimBridgeMethod(_ name: String = "") =
  #externalMacro(module: "SlimBridgeMacroImplementation", type: "SlimBridgeMethodMacro")

/// Marks a `static` function of a ``SlimBridgeModule(_:)`` type as an event
/// declaration, named `module.functionName` (or `module.name` when the
/// attribute names one).
///
/// The function declares the event: its name is the event member name and its
/// single parameter's type is the payload type, a `Codable` value declared
/// inside the module type. Omit the parameter for an event without a payload.
///
/// The declared function is never called: the macro generates the typed
/// `emit…(on:_:)` helper that sends the event, and the definition entry the
/// module's method definition file describes the event. The macro itself
/// expands to nothing.
@attached(peer)
public macro SlimBridgeEvent(_ name: String = "") =
  #externalMacro(module: "SlimBridgeMacroImplementation", type: "SlimBridgeEventMacro")