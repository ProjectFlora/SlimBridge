//
// The method definition builder (issue #54): turns the methods, events, and
// nested types of a `@SlimBridgeModule` declaration into the JSON of
// spec/method-definitions.md (format 1).
//
// A named type a method or event references becomes a `$defs` entry, and the
// types that entry references are collected the same way, so `$defs` holds
// exactly the reachable types. A reference cycle is reported only when every
// edge of it embeds its target by value: such a cycle has no finite Swift
// storage. One class reference or array/map indirection in the cycle breaks
// it, as the record-cycle rule of spec/method-definitions.md requires.
//
// The JSON is built as compact text with the members in a fixed order, so the
// output is deterministic and the generated `methodDefinitionJSON` and the
// written file are byte-identical for the same declaration.
//

import SwiftSyntax
import SwiftSyntaxMacros

/// The diagnostic for a declaration wrapped in conditional compilation: the
/// macro cannot evaluate `#if` (the plugin runs without the target's build
/// configuration), so a wire member that would differ between configurations
/// cannot be described. Shared by the module-level check in
/// `SlimBridgeModuleMacro` and the definition walks in this file.
let conditionalDeclarationMessage = "a declaration inside a conditional compilation block (#if) makes the module's wire shape depend on the build configuration, but the definition file describes one fixed shape and the macro cannot evaluate #if: move the declaration out of the conditional block"

/// A method collected from the module declaration, ready to become a definition
/// entry. The macro validates the declaration (static, names, parameter count)
/// and hands the types here for analysis.
struct CollectedMethod {
    /// The member name: the part after the dot (`add`).
    let memberName: String
    /// The Swift function the handler calls.
    let functionName: String
    /// The argument label at the call site, or `nil` for an unlabeled `_`.
    let argumentLabel: String?
    /// The params type, or `nil` when the method takes no parameters.
    let paramsType: TypeSyntax?
    /// The result type, or `nil` for a method that returns nothing.
    let resultType: TypeSyntax?
    let isAsync: Bool
    let isThrows: Bool
    /// The params declaration is variadic (`values: P...`): the wire still
    /// carries exactly one params record, which the handler forwards as the
    /// single variadic element, but the function the generated binding
    /// references has the variadic type `(P...) -> R`, which the non-variadic
    /// function type cannot convert to.
    let isVariadic: Bool
    /// The global-actor qualifier the declared function carries, as written
    /// (`"@MainActor "`), or `""` when it carries none. The generated binding
    /// preserves it in the function type: the unqualified synchronous type
    /// loses the isolation, which Swift 6 rejects (SE-0316), and the call
    /// from the bridge's async closure is awaited.
    let actorQualifier: String
}

/// An event collected from the module declaration.
struct CollectedEvent {
    let memberName: String
    /// The payload type, or `nil` for an event without a payload.
    let payloadType: TypeSyntax?
}

/// A nested type declaration the module can reference, resolved by name.
struct ModuleTypeDecl {
    /// `true` for a struct or class (a record), `false` for an enum.
    let isRecord: Bool
    /// `true` for a class or an enum: an edge that references the type is not
    /// a by-value storage edge, so a cycle through it can have finite storage.
    let isReference: Bool
    let decl: any DeclGroupSyntax
}

/// The kind of raw type an enum declares, in the definition file.
private enum RawKind {
    case string
    case integer
}

/// A type on the build stack, with the edge that reached it. `byValue` is
/// `true` when that edge embeds the type by value: a struct reached directly
/// or through an inline optional. It is `false` for a class or enum target
/// (a reference edge) and for a target behind an array or map (an
/// indirection).
private struct BuildingEntry {
    let name: String
    let byValue: Bool
}

/// Builds one module's definition JSON. Holds the diagnostics context, the
/// nested types, and the `$defs` being collected; `failed` is set by the first
/// diagnostic and aborts the build.
final class MethodDefinitionBuilder {
    private let context: any MacroExpansionContext
    private let moduleName: String
    private let typeDecls: [String: ModuleTypeDecl]
    /// The names of the `typealias` declarations inside the module: a use of
    /// one of these names resolves to the alias, not to the scalar the name
    /// matches, and the macro cannot resolve what the alias names.
    private let aliasNames: Set<String>
    /// The module's `typealias` declarations, name to the type each aliases:
    /// the witness checks follow chains of local aliases through them
    /// (see `namesType`).
    private let moduleAliasTargets: [String: TypeSyntax]

    /// The module type's own name: a witness spelling qualified with it
    /// (`S.Code`) names a module-level declaration, and `namesType` resolves
    /// the trailing name through the module's aliases.
    private let moduleTypeName: String

    /// `$defs` entries as `"Name":{...}` fragments, in completion order.
    private var defFragments: [String] = []
    private var defNames: Set<String> = []
    /// The record types currently being built, for cycle detection, each with
    /// the edge that reached it (see `BuildingEntry`).
    private var buildingStack: [BuildingEntry] = []
    /// The names of the records reachable from any method's params through the
    /// members the wire carries: these are decoded, so an initialized `let`
    /// constant is diagnosed in them (see `collectInputTypeNames`).
    private var inputTypeNames: Set<String> = []
    /// The bare scalar spellings the built definitions exposed: the generated
    /// module carries a compile-time identity check for each of them, so a
    /// file-scope `typealias` that shadows the name — outside the macro's
    /// view, where the wire follows the shadowed resolution while the
    /// definition still advertises the scalar — fails the app's build instead
    /// of shipping a definition the wire contradicts. Canonical
    /// `Swift.`-qualified spellings cannot be shadowed and are not collected.
    private(set) var exposedScalarNames: Set<String> = []
    private(set) var failed = false

    init(
        context: any MacroExpansionContext,
        moduleName: String,
        moduleTypeName: String,
        typeDecls: [String: ModuleTypeDecl],
        aliasNames: Set<String>,
        moduleAliasTargets: [String: TypeSyntax]
    ) {
        self.context = context
        self.moduleName = moduleName
        self.moduleTypeName = moduleTypeName
        self.typeDecls = typeDecls
        self.aliasNames = aliasNames
        self.moduleAliasTargets = moduleAliasTargets
    }

    /// Builds the whole file. Returns `nil` after diagnosing when anything is
    /// invalid.
    func build(methods: [CollectedMethod], events: [CollectedEvent]) -> String? {
        // Collect the input types before building anything: a definition is
        // built once and shared by every method that references the type, so
        // which direction reaches it first must not decide the diagnosis.
        for method in methods {
            if let paramsType = method.paramsType {
                collectInputTypeNames(paramsType)
            }
        }
        var methodParts: [String] = []
        for method in methods {
            guard let entry = methodDefinition(method) else { return nil }
            methodParts.append("\(jsonString(method.memberName)):\(entry)")
        }
        var eventParts: [String] = []
        for event in events {
            guard let entry = eventDefinition(event) else { return nil }
            eventParts.append("\(jsonString(event.memberName)):\(entry)")
        }
        var json = "{\"format\":1,\"module\":\(jsonString(moduleName))"
        json += ",\"methods\":{" + methodParts.joined(separator: ",") + "}"
        json += ",\"events\":{" + eventParts.joined(separator: ",") + "}"
        if !defFragments.isEmpty {
            json += ",\"$defs\":{" + defFragments.joined(separator: ",") + "}"
        }
        json += "}"
        return failed ? nil : json
    }

    // MARK: - Methods and events

    private func methodDefinition(_ method: CollectedMethod) -> String? {
        var parts: [String] = []
        if let paramsType = method.paramsType {
            guard let paramsExpr = paramsExpression(paramsType) else { return nil }
            parts.append("\"params\":\(paramsExpr)")
        }
        let resultExpr: String
        if let resultType = method.resultType {
            guard let expr = typeExpression(resultType, byValue: false) else { return nil }
            resultExpr = expr
        } else {
            resultExpr = nullTypeExpression
        }
        parts.append("\"result\":\(resultExpr)")
        return "{" + parts.joined(separator: ",") + "}"
    }

    private func eventDefinition(_ event: CollectedEvent) -> String? {
        guard let payloadType = event.payloadType else { return "{}" }
        guard let dataExpr = typeExpression(payloadType, byValue: false) else { return nil }
        return "{\"data\":\(dataExpr)}"
    }

    /// The `params` type expression: a record (a named struct or class) or a
    /// map (`[String: V]`), and nothing else (protocol §4 allows an object).
    private func paramsExpression(_ paramsType: TypeSyntax) -> String? {
        if let dictionary = paramsType.as(DictionaryTypeSyntax.self) {
            guard isStandardStringKey(dictionary.key) else {
                diagnose(at: paramsType, "the params map must have String keys", id: "params-map-key")
                return nil
            }
            return typeExpression(paramsType, byValue: false)
        }
        if let identifier = paramsType.as(IdentifierTypeSyntax.self),
           let decl = typeDecls[unescapedIdentifier(identifier.name.text)], decl.isRecord {
            return typeExpression(paramsType, byValue: false)
        }
        if let identifier = paramsType.as(IdentifierTypeSyntax.self),
           aliasNames.contains(unescapedIdentifier(identifier.name.text)) {
            diagnoseTypealiasUse(unescapedIdentifier(identifier.name.text), at: paramsType)
            return nil
        }
        diagnose(
            at: paramsType,
            "the params of a bridge method must be a record (a Codable struct or class declared in the module) or a map ([String: Value]); the definition file describes an object",
            id: "params-not-object")
        return nil
    }

    // MARK: - Type expressions

    /// The type expression of `type`, adding every named type it references to
    /// `$defs`. `byValue` says whether this expression is stored by value in
    /// the parent: an optional wraps inline, so the edge reaches the wrapped
    /// type the same way, while an array or map element sits behind an
    /// indirection. Returns `nil` after diagnosing when `type` is not
    /// supported.
    func typeExpression(_ type: TypeSyntax, byValue: Bool) -> String? {
        if let identifier = type.as(IdentifierTypeSyntax.self) {
            return identifierTypeExpression(identifier, byValue: byValue)
        }
        if let optional = type.as(OptionalTypeSyntax.self) {
            if optional.wrappedType.as(OptionalTypeSyntax.self) != nil {
                diagnose(at: type, "an optional cannot wrap an optional (T??); the definition format has one nullable shape", id: "double-optional")
                return nil
            }
            guard let inner = typeExpression(optional.wrappedType, byValue: byValue) else { return nil }
            return "{\"anyOf\":[" + inner + ",{\"type\":\"null\"}]}"
        }
        if let array = type.as(ArrayTypeSyntax.self) {
            guard let element = typeExpression(array.element, byValue: false) else { return nil }
            return "{\"type\":\"array\",\"items\":" + element + "}"
        }
        if let dictionary = type.as(DictionaryTypeSyntax.self) {
            guard isStandardStringKey(dictionary.key) else {
                diagnose(at: type, "a map key must be String", id: "map-key")
                return nil
            }
            if dictionary.key.as(IdentifierTypeSyntax.self) != nil {
                // A bare String key resolves like any other bare scalar
                // spelling: collect it for the identity check.
                exposedScalarNames.insert("String")
            }
            guard let value = typeExpression(dictionary.value, byValue: false) else { return nil }
            return "{\"type\":\"object\",\"additionalProperties\":" + value + "}"
        }
        if let member = type.as(MemberTypeSyntax.self),
           member.baseType.as(IdentifierTypeSyntax.self)?.name.text == "Swift" {
            // The canonical scalar spelling: module-qualified, so no
            // typealias — at file scope or anywhere outside the module,
            // where the macro's view ends — can shadow the name, and the
            // definition and the wire cannot disagree about it. Only the
            // standard library's scalar types are in the table; any other
            // qualified name falls through to the unsupported diagnostic.
            let name = unescapedIdentifier(member.name.text)
            if let scalar = scalarJSONTypes[name] {
                return "{\"type\":\"\(scalar)\"}"
            }
        }
        diagnose(at: type, "unsupported type \(type.trimmed.description): the definition format maps scalars, arrays, maps, optionals, and Codable types declared inside the module", id: "unsupported-type")
        return nil
    }

    private func identifierTypeExpression(_ identifier: IdentifierTypeSyntax, byValue: Bool) -> String? {
        if identifier.genericArgumentClause != nil {
            diagnose(at: identifier, "unsupported type \(identifier.trimmed.description): a generic instantiation has no type expression in the definition format", id: "unsupported-type")
            return nil
        }
        let name = unescapedIdentifier(identifier.name.text)
        // A nested type of the module shadows a same-named scalar: inside the
        // declaration Swift resolves the name to the nested type, and the
        // generated closure decodes that type, so the definition describes the
        // nested type too instead of the scalar the name matches.
        if let decl = typeDecls[name] {
            // A class or enum target is a reference edge, never by value; a struct
            // target is by value when the whole path to it is inline.
            return reference(name: name, decl: decl, at: identifier, byValue: byValue && !decl.isReference)
        }
        // A typealias declared inside the module shadows the scalar the name
        // matches: `typealias Int = String` makes a member of type `Int`
        // decode a string, while the name matches the integer scalar. The
        // macro cannot resolve what the alias names, so the wire type behind
        // the use is unknowable: diagnose the use instead of emitting the
        // scalar the name matches.
        if aliasNames.contains(name) {
            diagnoseTypealiasUse(name, at: identifier)
            return nil
        }
        if let scalar = scalarJSONTypes[name] {
            // The bare spelling reaches the definition: collect it for the
            // generated identity check (see `exposedScalarNames`).
            exposedScalarNames.insert(name)
            return "{\"type\":\"\(scalar)\"}"
        }
        diagnose(
            at: identifier,
            "unsupported type \(name): not a scalar, and no type of that name is declared inside the module (a macro only sees the declaration it is attached to)",
            id: "unknown-type")
        return nil
    }

    // MARK: - $defs

    /// The `$ref` to `name`, building its definition the first time.
    /// `byValue` says whether this edge embeds `decl` by value. A cycle is an
    /// error only when every edge of it embeds its target by value: such a
    /// cycle cannot have a finite Swift storage. One class reference or
    /// array/map indirection anywhere in the cycle breaks it.
    private func reference(name: String, decl: ModuleTypeDecl, at node: some SyntaxProtocol, byValue: Bool) -> String? {
        let ref = "{\"$ref\":\"#/$defs/" + name + "\"}"
        if defNames.contains(name) {
            // The cycle runs from `name` down the build stack to the type
            // being built and back through this edge: the edges above `name`
            // on the stack, plus this one. It is by-value only when all of
            // them are.
            if let index = buildingStack.firstIndex(where: { $0.name == name }),
               byValue, buildingStack[(index + 1)...].allSatisfy(\.byValue) {
                diagnose(
                    at: node,
                    "type \(name) references itself through by-value structs, which cannot have a finite size; declare it as a final class so the reference breaks the cycle (spec/method-definitions.md §8)",
                    id: "record-cycle")
                return nil
            }
            return ref
        }
        guard isValidDefName(name) else {
            diagnose(at: node, "type name \(name) is not PascalCase, so the definition file cannot reference it as a $defs key", id: "def-name")
            return nil
        }
        guard hasCodableConformance(decl.decl) else {
            diagnose(at: node, "type \(name) must conform to Codable: the definition file describes how it encodes, and the generated handlers decode and encode it", id: "not-codable")
            return nil
        }
        // A type's own `init(from:)` or `encode(to:)` replaces the
        // synthesized conformance the definition file describes: the wire
        // format is whatever the custom code produces, which the macro
        // cannot see or describe. An enum's `init(rawValue:)` is the lookup
        // the synthesized conformance routes raw values through, so a custom
        // one decides which wire strings select which case the same way.
        if !typeReliesOnSynthesizedCoding(of: decl, name: name) {
            return nil
        }
        defNames.insert(name)
        buildingStack.append(BuildingEntry(name: name, byValue: byValue))
        let json = decl.isRecord ? recordDefinition(decl.decl, recordName: name) : enumDefinition(decl.decl)
        buildingStack.removeLast()
        guard let json else { return nil }
        defFragments.append("\(jsonString(name)):\(json)")
        return ref
    }

    /// Whether a type relies on the synthesized Codable conformance the
    /// definition file describes, diagnosing and returning `false` when it
    /// declares a coding customization instead: its own `init(from:)` or
    /// `encode(to:)` with the single parameter the protocol requires and the
    /// parameter type the protocol names, or — for an enum — an
    /// `init(rawValue:)` with one of the raw types the definition format
    /// supports. A macro cannot resolve a typealias, so only the spelled-out
    /// protocol names (`Decoder`, `Encoder`, `any`-applied, and qualified with
    /// the `Swift` module) count as the witness: a record with an
    /// `init(from: Int)` overload still synthesizes `init(from: Decoder)` and
    /// must not be diagnosed.
    @discardableResult
    private func typeReliesOnSynthesizedCoding(of decl: ModuleTypeDecl, name: String) -> Bool {
        let tail = "the definition file describes the wire format of the synthesized Codable, and custom coding can give the type any shape (a single-value container, for one, encodes the whole value as one bare value; an enum can write values other than its raw values), which the macro cannot describe"
        // The record's or enum's own typealiases, which shadow the module's
        // in its scope: the witness checks follow chains through both
        // (see `namesType`). The record's or enum's own concrete type names
        // shadow the standard-library names the same way.
        var localAliases: [String: TypeSyntax] = [:]
        for member in decl.decl.memberBlock.members {
            if let alias = member.decl.as(TypeAliasDeclSyntax.self) {
                localAliases[unescapedIdentifier(alias.name.text)] = alias.initializer.value
            }
        }
        let localTypes = recordLocalTypeNames(of: decl.decl)
        for member in decl.decl.memberBlock.members {
            if let initializer = member.decl.as(InitializerDeclSyntax.self),
               initializer.signature.parameterClause.parameters.count == 1,
               let parameter = initializer.signature.parameterClause.parameters.first {
                // An escaped witness name declares the same witness: the
                // token text keeps the backticks, the witness does not.
                if unescapedIdentifier(parameter.firstName.text) == "from",
                   namesType(parameter.type, "Decoder", localAliases: localAliases, localTypes: localTypes) {
                    diagnose(at: member.decl, "type \(name) declares its own init(from:): \(tail)", id: "custom-codable")
                    return false
                }
                // A custom raw-value lookup decides which wire strings select
                // which case, like the coding witnesses: an alias spelling
                // the raw type resolves through the chain like every other
                // witness spelling.
                if !decl.isRecord, unescapedIdentifier(parameter.firstName.text) == "rawValue",
                   let rawType = rawTypeName(of: decl.decl),
                   namesType(parameter.type, rawType, localAliases: localAliases, localTypes: localTypes) {
                    diagnose(at: member.decl, "type \(name) declares its own init(rawValue:): \(tail)", id: "custom-codable")
                    return false
                }
            }
            if let function = member.decl.as(FunctionDeclSyntax.self),
               unescapedIdentifier(function.name.text) == "encode",
               function.signature.parameterClause.parameters.count == 1,
               let parameter = function.signature.parameterClause.parameters.first,
               unescapedIdentifier(parameter.firstName.text) == "to",
               namesType(parameter.type, "Encoder", localAliases: localAliases, localTypes: localTypes) {
                diagnose(at: member.decl, "type \(name) declares its own encode(to:): \(tail)", id: "custom-codable")
                return false
            }
        }
        return true
    }

    /// The raw type name of an enum the definition format supports (`String`
    /// or an integer scalar), matching `rawKind`, or `nil` for anything else.
    private func rawTypeName(of decl: any DeclGroupSyntax) -> String? {
        guard let inheritance = decl.inheritanceClause else { return nil }
        for inherited in inheritance.inheritedTypes {
            guard let name = inherited.type.as(IdentifierTypeSyntax.self)?.name.text else { continue }
            if name == "String" || scalarJSONTypes[name] == "integer" { return name }
        }
        return nil
    }

    /// Whether `key` is the standard-library `String` the definition format's
    /// maps require: the canonical `Swift.String` qualification — no typealias
    /// can shadow a module-qualified name — or the bare spelling when no
    /// module declaration shadows the name. A nested record or a module-level
    /// typealias of that name is the key type — Swift's dictionary encoder
    /// writes an array of alternating keys and values for a non-String key,
    /// not the object the definition would advertise — and a key that is a
    /// module alias names a type the macro cannot resolve.
    private func isStandardStringKey(_ key: TypeSyntax) -> Bool {
        if let member = key.as(MemberTypeSyntax.self),
           member.baseType.as(IdentifierTypeSyntax.self)?.name.text == "Swift",
           unescapedIdentifier(member.name.text) == "String" {
            return true
        }
        guard let identifier = key.as(IdentifierTypeSyntax.self),
              unescapedIdentifier(identifier.name.text) == "String" else { return false }
        return typeDecls["String"] == nil && !aliasNames.contains("String")
    }

    /// Whether `type` names the type `name` — a coding protocol the Codable
    /// protocols require for their witnesses (`Decoder`, `Encoder`), or an
    /// enum's raw type: spelled directly (plain, with the `any` existential
    /// marker, or `Swift.`-qualified, matched bare) or through a chain of
    /// local typealiases. Each alias's right-hand side resolves in the scope
    /// where the alias is declared — Swift resolves the record's or enum's
    /// own aliases in its scope (shadowing the module's names), and a module
    /// alias's right-hand side in module scope even after the chain started
    /// in the record. A name a declaration in scope shadows — an alias or a
    /// concrete type of that name — is the shadowing declaration, not the
    /// standard-library spelling, so a bare match is only the protocol where
    /// no shadowing declaration holds the name, and a chain through a name a
    /// local concrete type holds stops there: the local type shadows the
    /// module's alias, and the method takes the local type. The record's or
    /// enum's own declarations shadow only while the chain is in the local
    /// scope, and the module's declarations shadow in both (a module alias's
    /// right-hand side resolves in module scope, where the local names are
    /// out of sight). A
    /// spelling qualified with the module type's own name (`S.Code`) names a
    /// module-level declaration: its trailing name resolves through the
    /// module's aliases. The visited names are per scope: the record's alias
    /// and the module's alias with one name are different declarations, and
    /// a chain may pass through both — a true cycle repeats a name within one
    /// scope. A chain that cycles or ends at any other name names no protocol
    /// here, so an unrelated overload stays unrelated.
    private func namesType(
        _ type: TypeSyntax, _ name: String,
        localAliases: [String: TypeSyntax], localTypes: Set<String>
    ) -> Bool {
        var current = type
        var inLocalScope = true
        var visitedLocal: Set<String> = []
        var visitedModule: Set<String> = []
        while true {
            if let someOrAny = current.as(SomeOrAnyTypeSyntax.self) {
                guard someOrAny.someOrAnySpecifier.text == "any" else { return false }
                current = someOrAny.constraint
                continue
            }
            if let member = current.as(MemberTypeSyntax.self) {
                let base = member.baseType.as(IdentifierTypeSyntax.self)
                    .map { unescapedIdentifier($0.name.text) }
                let trailing = unescapedIdentifier(member.name.text)
                if base == "Swift" {
                    return trailing == name
                }
                // A module-qualified spelling of a module alias (`S.Code`):
                // the trailing name is the alias, and its right-hand side
                // resolves in module scope, the alias's declaring scope.
                if base == moduleTypeName, let target = moduleAliasTargets[trailing] {
                    guard visitedModule.insert(trailing).inserted else { return false }
                    inLocalScope = false
                    current = target
                    continue
                }
                return false
            }
            guard let identifier = current.as(IdentifierTypeSyntax.self) else { return false }
            let bare = unescapedIdentifier(identifier.name.text)
            // The bare spelling is the protocol only where no declaration in
            // scope shadows the name. Shadowing is scope-relative: the
            // record's or enum's own aliases and types shadow the name only
            // while the chain is in the local scope — once the chain steps
            // into a module alias, its right-hand side resolves in module
            // scope, where the local names are out of sight and only the
            // module's declarations shadow. A shadowed name falls through:
            // the alias chain below resolves it, or stops where none follows.
            if bare == name {
                let shadowed = moduleAliasTargets[bare] != nil || typeDecls[bare] != nil
                    || (inLocalScope
                        && (localAliases[bare] != nil || localTypes.contains(bare)))
                if !shadowed { return true }
            }
            if inLocalScope {
                // A concrete declaration in the local scope shadows the
                // module's names: the name is the local type, not the module
                // alias, and the chain stops — the method takes the local
                // type, an unrelated overload rather than a witness spelling.
                guard !localTypes.contains(bare) else { return false }
                if let localTarget = localAliases[bare] {
                    guard visitedLocal.insert(bare).inserted else { return false }
                    current = localTarget
                } else if let moduleTarget = moduleAliasTargets[bare] {
                    // The module alias's right-hand side resolves in module
                    // scope: the record's shadowing names are out of sight.
                    guard visitedModule.insert(bare).inserted else { return false }
                    inLocalScope = false
                    current = moduleTarget
                } else {
                    return false
                }
            } else {
                guard let moduleTarget = moduleAliasTargets[bare],
                      visitedModule.insert(bare).inserted else { return false }
                current = moduleTarget
            }
        }
    }

    private func recordDefinition(_ decl: any DeclGroupSyntax, recordName: String) -> String? {
        // An explicit `CodingKeys` renames the wire keys: the synthesized
        // Codable encodes and decodes each member under its case's raw value
        // (or the case name), and members without a case take no part in the
        // wire format at all. `nil` means the record declares no `CodingKeys`,
        // so the keys are the property names.
        let keyMap = codingKeyMap(of: decl)
        // A record's own member block declares names that shadow what the
        // definition resolves inside the record: a typealias and a concrete
        // type (a nested struct, class, enum, or actor). Swift resolves a
        // member's type to the record-local declaration first, so the
        // definition must not describe the scalar or the module-level type
        // the same name matches.
        let recordAliases = recordAliasNames(of: decl)
        let recordLocalTypes = recordLocalTypeNames(of: decl)
        // A typealias named CodingKeys renames the key map: synthesis uses
        // the enum the alias names (verified: the encoded keys are the
        // aliased enum's raw values), and the macro cannot resolve what the
        // alias names. Diagnose instead of defaulting to property names.
        if let alias = codingKeysAlias(of: decl) {
            diagnose(
                at: alias,
                "the record declares its CodingKeys through a typealias: the wire keys come from the enum the alias names, which the macro cannot resolve (a macro only sees the declaration it is attached to); declare the CodingKeys enum directly, without an alias",
                id: "coding-keys")
            return nil
        }
        var members: [String] = []
        var required: [String] = []
        var wireKeys: Set<String> = []
        for member in decl.memberBlock.members {
            // A conditional member would exist only in some build
            // configurations: the required wire keys would differ between
            // them, while the definition file describes one fixed shape.
            if let conditional = member.decl.as(IfConfigDeclSyntax.self) {
                diagnoseConditionalDeclaration(conditional)
                return nil
            }
            guard let variable = member.decl.as(VariableDeclSyntax.self) else { continue }
            if variable.modifiers.contains(where: { $0.name.text == "static" }) { continue }
            if !variable.attributes.isEmpty {
                diagnose(at: variable, "a property with an attribute (a property wrapper) has no type expression the definition format can describe", id: "wrapped-property")
                return nil
            }
            // A lazy property takes no part in the synthesized Codable: its
            // storage is created on first access, so the synthesized encoder
            // omits it and the synthesized decoder ignores its key (a
            // CodingKeys case cannot even name it), and it is not a member of
            // the wire format in either direction.
            if variable.modifiers.contains(where: { $0.name.text == "lazy" }) { continue }
            for binding in variable.bindings {
                // A computed property is not encoded. A stored property with
                // `willSet`/`didSet` observers is: the observers do not change
                // the storage, and the synthesized Codable encodes it.
                if isComputed(binding) { continue }
                guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self) else {
                    diagnose(at: binding, "only named properties can be members of a record", id: "bad-pattern")
                    return nil
                }
                let name = unescapedIdentifier(pattern.identifier.text)
                // With explicit CodingKeys, only the properties a case names
                // take part in the wire format. A property no case names is
                // skipped before its name is validated: the §6 rule binds the
                // wire key, and a Swift name no case maps never reaches it.
                if let keyMap, keyMap[name] == nil { continue }
                let wireKey = keyMap?[name] ?? name
                // The definition file names the wire key, so the §6
                // lowerCamelCase segment rule applies to it: a CodingKeys raw
                // value can rename a key to a spelling the format forbids.
                guard isValidNameSegment(wireKey) else {
                    let subject = wireKey == name
                        ? "property name \(name)"
                        : "the wire key \"\(wireKey)\" of property \(name)"
                    diagnose(at: pattern, "\(subject) is not one lowerCamelCase segment (spec/method-definitions.md §6)", id: "property-name")
                    return nil
                }
                // Two cases cannot name one key: the definition file holds
                // one member per key, and a duplicate would emit an object
                // with the same member twice.
                guard wireKeys.insert(wireKey).inserted else {
                    diagnose(at: pattern, "the wire key \"\(wireKey)\" is declared more than once: two CodingKeys cases name it, and the definition file cannot hold two members under one key", id: "wire-key-duplicate")
                    return nil
                }
                guard let annotation = binding.typeAnnotation else {
                    diagnose(at: pattern, "property \(name) has no explicit type; the macro needs an annotation to describe it", id: "property-type")
                    return nil
                }
                let type = annotation.type
                // A record-local alias or type shadows the name here:
                // diagnose before the double-optional check and the scalar
                // or module-type fallback would describe the wire type the
                // record-local declaration replaced.
                if diagnoseRecordLocalShadows(
                    type, aliases: recordAliases, localTypes: recordLocalTypes, recordName: recordName
                ) {
                    return nil
                }
                // A double optional has no shape the format can name, and the
                // synthesized decoder reads the member with decodeIfPresent,
                // which cannot tell a missing key from an explicit null: the
                // emitted definition would advertise a distinction the handler
                // cannot observe.
                if let optional = type.as(OptionalTypeSyntax.self),
                   optional.wrappedType.as(OptionalTypeSyntax.self) != nil {
                    diagnose(at: pattern, "an optional member cannot wrap an optional (T??); the definition format has one nullable shape, and the synthesized decoder cannot tell a missing key from an explicit null", id: "double-optional")
                    return nil
                }
                // An initialized let is a constant the synthesized decoder
                // cannot overwrite: in a record the params coding reaches, the
                // handler runs with the constant whatever the caller sends,
                // while the definition would advertise a member the input
                // never carries. The same record used only as a result is
                // encoded with its constant intact and stays valid, so the
                // diagnosis is scoped to the input types (see
                // `collectInputTypeNames`). An uninitialized let and a var
                // with a default value are both decodable and stay valid.
                if variable.bindingSpecifier.text == "let", binding.initializer != nil,
                   inputTypeNames.contains(recordName) {
                    diagnose(at: pattern, "property \(name) is a let bound to an initial value: the synthesized decoder cannot overwrite it, so the handler always sees the constant while the definition file would advertise a member the input never carries; use a var with a default value or move the constant out of the record", id: "initialized-let")
                    return nil
                }
                // An optional member is absent when nil (§7), so its type
                // expression is the wrapped type and its name is not required.
                let memberType = type.as(OptionalTypeSyntax.self)?.wrappedType ?? type
                // The member is stored inline in the record, so the edge
                // reaches the member type by value (an array or map inside the
                // member type breaks it; see `typeExpression`).
                guard let expr = typeExpression(memberType, byValue: true) else { return nil }
                members.append("\(jsonString(wireKey)):\(expr)")
                if type.as(OptionalTypeSyntax.self) == nil {
                    required.append(wireKey)
                }
            }
        }
        var json = "{\"type\":\"object\",\"properties\":{" + members.joined(separator: ",") + "}"
        if !required.isEmpty {
            json += ",\"required\":[" + required.map { jsonString($0) }.joined(separator: ",") + "]"
        }
        json += "}"
        return json
    }

    /// The wire keys of a record's explicit `CodingKeys`: each case name to the
    /// key the synthesized Codable uses for it (the case's plain string raw
    /// value, or the case name). `nil` when the record declares no
    /// `CodingKeys`, so the keys are the property names. A case whose key a
    /// macro cannot name from the source (an interpolated or escaped literal)
    /// and any other member of the enum are diagnosed: the definition file
    /// must name exactly the keys Codable reads and writes.
    private func codingKeyMap(of decl: any DeclGroupSyntax) -> [String: String]? {
        var keysDecl: EnumDeclSyntax?
        for member in decl.memberBlock.members {
            if let enumDecl = member.decl.as(EnumDeclSyntax.self),
               unescapedIdentifier(enumDecl.name.text) == "CodingKeys" {
                keysDecl = enumDecl
            }
        }
        guard let keysDecl else { return nil }
        guard rawKind(of: keysDecl) == .string else {
            diagnose(at: keysDecl, "a CodingKeys enum must declare String as its raw type: the synthesized keys are the raw values, and the definition file names them as strings", id: "coding-keys")
            return nil
        }
        var map: [String: String] = [:]
        for member in keysDecl.memberBlock.members {
            if let conditional = member.decl.as(IfConfigDeclSyntax.self) {
                diagnoseConditionalDeclaration(conditional)
                return nil
            }
            guard let caseDecl = member.decl.as(EnumCaseDeclSyntax.self) else {
                diagnose(at: member.decl, "a CodingKeys enum can only declare cases: another member makes the wire keys no longer the raw values the definition file can name", id: "coding-keys")
                return nil
            }
            for element in caseDecl.elements {
                let caseName = unescapedIdentifier(element.name.text)
                let wire: String
                if let raw = element.rawValue?.value {
                    guard let literal = raw.as(StringLiteralExprSyntax.self),
                          literal.segments.count == 1,
                          let segment = literal.segments.first?.as(StringSegmentSyntax.self) else {
                        diagnose(at: element, "the raw value of CodingKeys case \(caseName) must be a plain string literal", id: "enum-raw-value")
                        return nil
                    }
                    // The definition file names the key Codable encodes, and a
                    // macro sees the source spelling: diagnose escapes rather
                    // than evaluate them (the same rule as an enum raw value).
                    guard !segment.content.text.contains("\\") else {
                        diagnose(at: element, "the raw value of CodingKeys case \(caseName) must be a plain string literal without escape sequences: the definition file names the encoded value, and a macro cannot evaluate escapes", id: "enum-raw-value")
                        return nil
                    }
                    wire = segment.content.text
                } else {
                    wire = caseName
                }
                map[caseName] = wire
            }
        }
        return map
    }

    /// Collects the names of the records a params type reaches through the
    /// members the wire carries, so `recordDefinition` can diagnose the
    /// initialized `let` constants only in the records that are decoded. The
    /// walk mirrors `recordDefinition`'s filters: static and lazy members,
    /// computed properties, property wrappers, and properties no `CodingKeys`
    /// case names take no part in the wire format, so the types behind them
    /// are not input types. An enum cannot reference a nested record (its raw
    /// types are scalars), so the walk stops at enums, and it never diagnoses
    /// on its own: a shape the build rejects is diagnosed there.
    private func collectInputTypeNames(_ type: TypeSyntax) {
        if let identifier = type.as(IdentifierTypeSyntax.self) {
            guard identifier.genericArgumentClause == nil else { return }
            let name = unescapedIdentifier(identifier.name.text)
            guard let decl = typeDecls[name], decl.isRecord else { return }
            guard inputTypeNames.insert(name).inserted else { return }
            let caseNames = codingKeyCaseNames(of: decl.decl)
            for member in decl.decl.memberBlock.members {
                guard let variable = member.decl.as(VariableDeclSyntax.self) else { continue }
                if variable.modifiers.contains(where: { $0.name.text == "static" }) { continue }
                if !variable.attributes.isEmpty { continue }
                if variable.modifiers.contains(where: { $0.name.text == "lazy" }) { continue }
                for binding in variable.bindings {
                    if isComputed(binding) { continue }
                    guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self) else { continue }
                    if let caseNames, !caseNames.contains(unescapedIdentifier(pattern.identifier.text)) { continue }
                    if let annotation = binding.typeAnnotation {
                        collectInputTypeNames(annotation.type)
                    }
                }
            }
        } else if let optional = type.as(OptionalTypeSyntax.self) {
            collectInputTypeNames(optional.wrappedType)
        } else if let array = type.as(ArrayTypeSyntax.self) {
            collectInputTypeNames(array.element)
        } else if let dictionary = type.as(DictionaryTypeSyntax.self) {
            collectInputTypeNames(dictionary.value)
        }
    }

    /// The case names of a record's `CodingKeys` enum, or `nil` when it
    /// declares none: a member no case names takes no part in the wire format.
    /// Only the names matter here; the wire keys themselves are
    /// `codingKeyMap`'s job, with its diagnostics.
    private func codingKeyCaseNames(of decl: any DeclGroupSyntax) -> Set<String>? {
        var caseNames: Set<String>?
        for member in decl.memberBlock.members {
            guard let enumDecl = member.decl.as(EnumDeclSyntax.self), unescapedIdentifier(enumDecl.name.text) == "CodingKeys" else { continue }
            var names: Set<String> = []
            for caseMember in enumDecl.memberBlock.members {
                guard let caseDecl = caseMember.decl.as(EnumCaseDeclSyntax.self) else { continue }
                for element in caseDecl.elements {
                    names.insert(unescapedIdentifier(element.name.text))
                }
            }
            caseNames = names
        }
        return caseNames
    }

    /// Whether a binding declares a computed property. A stored property may
    /// carry `willSet`/`didSet` observers and still take part in the
    /// synthesized `Codable`; a `get`, `set`, `_read`, or `modify` accessor
    /// makes the property computed.
    private func isComputed(_ binding: PatternBindingSyntax) -> Bool {
        guard let accessorBlock = binding.accessorBlock else { return false }
        switch accessorBlock.accessors {
        case .getter:
            // The `{ expr }` shorthand is a computed property.
            return true
        case .accessors(let accessors):
            for accessor in accessors {
                let specifier = accessor.accessorSpecifier.text
                if specifier != "willSet" && specifier != "didSet" {
                    return true
                }
            }
            return false
        }
    }

    private func enumDefinition(_ decl: any DeclGroupSyntax) -> String? {
        guard let kind = rawKind(of: decl) else {
            diagnose(at: decl, "an enum used in a definition file must declare a String or integer raw type, so its cases have wire values", id: "enum-raw")
            return nil
        }
        var values: [String] = []
        var seen = Set<String>()
        var caseCount = 0
        for member in decl.memberBlock.members {
            // A conditional case would carry its wire value only in some
            // build configurations: the enum's values would differ between
            // them, while the definition file describes one fixed set.
            if let conditional = member.decl.as(IfConfigDeclSyntax.self) {
                diagnoseConditionalDeclaration(conditional)
                return nil
            }
            guard let caseDecl = member.decl.as(EnumCaseDeclSyntax.self) else { continue }
            for element in caseDecl.elements {
                caseCount += 1
                let caseName = unescapedIdentifier(element.name.text)
                if kind == .string {
                    let value: String
                    if let raw = element.rawValue?.value {
                        // A single plain segment: an interpolated string has no
                        // single wire value the definition format could name.
                        guard let literal = raw.as(StringLiteralExprSyntax.self),
                              literal.segments.count == 1,
                              let segment = literal.segments.first?.as(StringSegmentSyntax.self) else {
                            diagnose(at: element, "the raw value of case \(caseName) must be a plain string literal", id: "enum-raw-value")
                            return nil
                        }
                        // The definition file names the value Codable encodes,
                        // and a macro sees the source spelling: an escape
                        // sequence like `"\u{41}"` would advertise the
                        // backslash sequence instead of the encoded value
                        // "A". Diagnose rather than evaluate escapes a macro
                        // cannot run.
                        guard !segment.content.text.contains("\\") else {
                            diagnose(at: element, "the raw value of case \(caseName) must be a plain string literal without escape sequences: the definition file names the encoded value, and a macro cannot evaluate escapes", id: "enum-raw-value")
                            return nil
                        }
                        value = segment.content.text
                    } else {
                        value = caseName
                    }
                    // Swift's string equality is canonical equivalence: a raw
                    // value with a canonically equivalent alternative spelling
                    // (a decomposed accent, a KELVIN SIGN "K", a reordered
                    // combining mark, for one) matches JSON strings the
                    // definition file does not list, and the macro cannot see
                    // an exact-value Codable conformance declared outside the
                    // module to know the handler compares bytes instead
                    // (spec/method-definitions.md §8). The declared value must
                    // be the only spelling of its equivalence class.
                    guard isUniquelySpelled(value) else {
                        diagnose(at: element, "the raw value of case \(caseName) must be the only spelling of its canonical equivalence class: Swift's string equality is canonical equivalence, so the handler would accept canonically equivalent strings the definition file does not list, and the macro cannot verify an exact-value Codable conformance declared outside the module (spec/method-definitions.md §8)", id: "enum-canonical")
                        return nil
                    }
                    guard seen.insert(value).inserted else {
                        diagnose(at: element, "string enum value \(jsonString(value)) is declared more than once", id: "enum-duplicate")
                        return nil
                    }
                    values.append(jsonString(value))
                } else {
                    guard let raw = element.rawValue?.value else {
                        diagnose(at: element, "integer enum case \(caseName) must declare an explicit integer raw value", id: "enum-raw-missing")
                        return nil
                    }
                    guard let value = integerValue(of: raw) else {
                        diagnose(at: element, "the raw value of case \(caseName) must be a plain integer literal", id: "enum-raw-value")
                        return nil
                    }
                    guard (-9007199254740991)...9007199254740991 ~= Int64(value) else {
                        diagnose(at: element, "the raw value of case \(caseName) is outside the JavaScript safe integer range", id: "enum-raw-range")
                        return nil
                    }
                    let key = String(value)
                    guard seen.insert(key).inserted else {
                        diagnose(at: element, "integer enum value \(key) is declared more than once", id: "enum-duplicate")
                        return nil
                    }
                    values.append(key)
                }
            }
        }
        guard caseCount > 0 else {
            diagnose(at: decl, "an enum in a definition file must declare at least one case", id: "enum-empty")
            return nil
        }
        let kindName = kind == .string ? "string" : "integer"
        return "{\"type\":\"\(kindName)\",\"enum\":[" + values.joined(separator: ",") + "]}"
    }

    /// The integer value of a raw-value expression: an integer literal, or a
    /// negated one (`-1`, which parses as a prefix operator). `nil` for
    /// anything else.
    private func integerValue(of expr: ExprSyntax) -> Int? {
        if let literal = expr.as(IntegerLiteralExprSyntax.self) {
            return Int(literal.literal.text)
        }
        if let prefix = expr.as(PrefixOperatorExprSyntax.self), prefix.operator.text == "-",
           let literal = prefix.expression.as(IntegerLiteralExprSyntax.self) {
            return Int("-" + literal.literal.text)
        }
        return nil
    }

    /// The raw kind of an enum: the first inherited type that is `String` or an
    /// integer scalar is the raw type. `nil` when the enum declares no raw type
    /// the definition format can describe.
    private func rawKind(of decl: any DeclGroupSyntax) -> RawKind? {
        guard let inheritance = decl.inheritanceClause else { return nil }
        for inherited in inheritance.inheritedTypes {
            guard let name = inherited.type.as(IdentifierTypeSyntax.self)?.name.text else { continue }
            if name == "String" { return .string }
            if scalarJSONTypes[name] == "integer" { return .integer }
        }
        return nil
    }

    /// Whether the declaration conforms to `Codable`, or to both `Decodable`
    /// and `Encodable`.
    private func hasCodableConformance(_ decl: any DeclGroupSyntax) -> Bool {
        guard let inheritance = decl.inheritanceClause else { return false }
        var names = Set<String>()
        for inherited in inheritance.inheritedTypes {
            if let name = inherited.type.as(IdentifierTypeSyntax.self)?.name.text {
                names.insert(name)
            }
        }
        return names.contains("Codable") || (names.contains("Decodable") && names.contains("Encodable"))
    }

    /// The diagnostic for a use of a module-local `typealias` (see
    /// `identifierTypeExpression` and `paramsExpression`).
    private func diagnoseTypealiasUse(_ name: String, at node: some SyntaxProtocol) {
        diagnose(
            at: node,
            "type \(name) is a typealias declared inside the module: the macro cannot resolve what the alias names (a macro only sees the declaration it is attached to), so the wire type behind the use is unknowable; use the aliased type directly, or declare that type inside the module",
            id: "typealias")
    }

    /// The record's `typealias CodingKeys`, when it declares one: synthesis
    /// uses the type the alias names for the wire keys, which the definition
    /// walk cannot resolve (see `recordDefinition`).
    private func codingKeysAlias(of decl: any DeclGroupSyntax) -> TypeAliasDeclSyntax? {
        for member in decl.memberBlock.members {
            if let alias = member.decl.as(TypeAliasDeclSyntax.self),
               unescapedIdentifier(alias.name.text) == "CodingKeys" {
                return alias
            }
        }
        return nil
    }

    /// The typealias names declared in the record's own member block: they
    /// shadow the names the record's members resolve, and a member typed with
    /// one of them is diagnosed (see `diagnoseRecordLocalShadows`). The names
    /// are compared bare: a backticked declaration names the same type the
    /// bare uses refer to.
    private func recordAliasNames(of decl: any DeclGroupSyntax) -> Set<String> {
        var names: Set<String> = []
        for member in decl.memberBlock.members {
            if let alias = member.decl.as(TypeAliasDeclSyntax.self) {
                names.insert(unescapedIdentifier(alias.name.text))
            }
        }
        return names
    }

    /// The concrete type names declared in the record's own member block:
    /// inside the record, Swift resolves these names to the record-local
    /// declarations, shadowing the scalars and the module-level types the
    /// definition would otherwise resolve them to. Compared bare: a
    /// backticked declaration names the same type the bare uses refer to.
    private func recordLocalTypeNames(of decl: any DeclGroupSyntax) -> Set<String> {
        var names: Set<String> = []
        for member in decl.memberBlock.members {
            let name: String?
            if let structDecl = member.decl.as(StructDeclSyntax.self) {
                name = structDecl.name.text
            } else if let classDecl = member.decl.as(ClassDeclSyntax.self) {
                name = classDecl.name.text
            } else if let enumDecl = member.decl.as(EnumDeclSyntax.self) {
                name = enumDecl.name.text
            } else if let actorDecl = member.decl.as(ActorDeclSyntax.self) {
                name = actorDecl.name.text
            } else {
                name = nil
            }
            if let name {
                names.insert(unescapedIdentifier(name))
            }
        }
        return names
    }

    /// Whether any name in `type` is shadowed in the record's own scope — a
    /// record-local `typealias` or a concrete type declared inside the
    /// record — diagnosing the first use. The walk covers every position of
    /// the type expression — optionals, array elements, and dictionary keys
    /// and values: a shadowed name is a shadowed name wherever it appears.
    private func diagnoseRecordLocalShadows(
        _ type: TypeSyntax, aliases: Set<String>, localTypes: Set<String>, recordName: String
    ) -> Bool {
        if let identifier = type.as(IdentifierTypeSyntax.self) {
            // Compared bare: `var value: `Int`` uses the type the bare `Int`
            // declaration names, and vice versa.
            let name = unescapedIdentifier(identifier.name.text)
            if aliases.contains(name) {
                diagnoseTypealiasUse(name, at: identifier)
                return true
            }
            if localTypes.contains(name) {
                diagnose(
                    at: identifier,
                    "type \(name) is declared inside the record \(recordName): inside the record Swift resolves the name to the record-local declaration, not to the scalar or the module-level type the name matches, and the definition file's $defs keys are the bare type names shared across the module, so a record-local type cannot be referenced; declare the type inside the module type instead",
                    id: "record-local-type")
                return true
            }
            return false
        }
        if let optional = type.as(OptionalTypeSyntax.self) {
            return diagnoseRecordLocalShadows(
                optional.wrappedType, aliases: aliases, localTypes: localTypes, recordName: recordName)
        }
        if let array = type.as(ArrayTypeSyntax.self) {
            return diagnoseRecordLocalShadows(
                array.element, aliases: aliases, localTypes: localTypes, recordName: recordName)
        }
        if let dictionary = type.as(DictionaryTypeSyntax.self) {
            if diagnoseRecordLocalShadows(
                dictionary.key, aliases: aliases, localTypes: localTypes, recordName: recordName) { return true }
            return diagnoseRecordLocalShadows(
                dictionary.value, aliases: aliases, localTypes: localTypes, recordName: recordName)
        }
        return false
    }

    /// The diagnostic for a declaration wrapped in conditional compilation
    /// (see `recordDefinition`, `enumDefinition`, and `codingKeyMap`).
    private func diagnoseConditionalDeclaration(_ conditional: IfConfigDeclSyntax) {
        diagnose(at: conditional, conditionalDeclarationMessage, id: "conditional-declaration")
    }

    private func diagnose(at node: some SyntaxProtocol, _ message: String, id: String) {
        failed = true
        diagnoseSlimBridge(context, at: node, message, id: id)
    }
}

/// The identifier as Swift names it, without source escaping: a backticked
/// identifier (`` `default` ``) declares the same case or property as the bare
/// one, and the synthesized raw values and wire keys use the bare spelling
/// (verified: `JSONEncoder` writes `"default"` for `case `default``, and the
/// wire key of `` var `default` `` is `"default"`). The token text keeps the
/// backticks, so an implicit value taken from a name must drop them too.
func unescapedIdentifier(_ text: String) -> String {
    guard text.count > 1, text.hasPrefix("`"), text.hasSuffix("`") else { return text }
    return String(text.dropFirst().dropLast())
}
