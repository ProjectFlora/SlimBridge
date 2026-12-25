//
// The method definition builder (issue #54): turns the methods, events, and
// nested types of a `@SlimBridgeModule` declaration into the JSON of
// spec/method-definitions.md (format 1).
//
// A named type a method or event references becomes a `$defs` entry, and the
// types that entry references are collected the same way, so `$defs` holds
// exactly the reachable types. A reference cycle through by-value `struct`s is
// reported (§8 requires a `final class` to break it); a cycle through a
// `class` is a reference cycle and is fine.
//
// The JSON is built as compact text with the members in a fixed order, so the
// output is deterministic and the generated `methodDefinitionJSON` and the
// written file are byte-identical for the same declaration.
//

import SwiftSyntax
import SwiftSyntaxMacros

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
    /// `true` for a class: reference storage, so a cycle through it is fine.
    let isReference: Bool
    let decl: any DeclGroupSyntax
}

/// The kind of raw type an enum declares, in the definition file.
private enum RawKind {
    case string
    case integer
}

/// Builds one module's definition JSON. Holds the diagnostics context, the
/// nested types, and the `$defs` being collected; `failed` is set by the first
/// diagnostic and aborts the build.
final class MethodDefinitionBuilder {
    private let context: any MacroExpansionContext
    private let moduleName: String
    private let typeDecls: [String: ModuleTypeDecl]

    /// `$defs` entries as `"Name":{...}` fragments, in completion order.
    private var defFragments: [String] = []
    private var defNames: Set<String> = []
    /// The record types currently being built, for cycle detection.
    private var buildingStack: [String] = []
    private(set) var failed = false

    init(
        context: any MacroExpansionContext,
        moduleName: String,
        typeDecls: [String: ModuleTypeDecl]
    ) {
        self.context = context
        self.moduleName = moduleName
        self.typeDecls = typeDecls
    }

    /// Builds the whole file. Returns `nil` after diagnosing when anything is
    /// invalid.
    func build(methods: [CollectedMethod], events: [CollectedEvent]) -> String? {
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
            guard let expr = typeExpression(resultType) else { return nil }
            resultExpr = expr
        } else {
            resultExpr = nullTypeExpression
        }
        parts.append("\"result\":\(resultExpr)")
        return "{" + parts.joined(separator: ",") + "}"
    }

    private func eventDefinition(_ event: CollectedEvent) -> String? {
        guard let payloadType = event.payloadType else { return "{}" }
        guard let dataExpr = typeExpression(payloadType) else { return nil }
        return "{\"data\":\(dataExpr)}"
    }

    /// The `params` type expression: a record (a named struct or class) or a
    /// map (`[String: V]`), and nothing else (protocol §4 allows an object).
    private func paramsExpression(_ paramsType: TypeSyntax) -> String? {
        if let dictionary = paramsType.as(DictionaryTypeSyntax.self) {
            guard dictionary.key.as(IdentifierTypeSyntax.self)?.name.text == "String" else {
                diagnose(at: paramsType, "the params map must have String keys", id: "params-map-key")
                return nil
            }
            return typeExpression(paramsType)
        }
        if let identifier = paramsType.as(IdentifierTypeSyntax.self),
           let decl = typeDecls[identifier.name.text], decl.isRecord {
            return typeExpression(paramsType)
        }
        diagnose(
            at: paramsType,
            "the params of a bridge method must be a record (a Codable struct or class declared in the module) or a map ([String: Value]); the definition file describes an object",
            id: "params-not-object")
        return nil
    }

    // MARK: - Type expressions

    /// The type expression of `type`, adding every named type it references to
    /// `$defs`. Returns `nil` after diagnosing when `type` is not supported.
    func typeExpression(_ type: TypeSyntax) -> String? {
        if let identifier = type.as(IdentifierTypeSyntax.self) {
            return identifierTypeExpression(identifier)
        }
        if let optional = type.as(OptionalTypeSyntax.self) {
            if optional.wrappedType.as(OptionalTypeSyntax.self) != nil {
                diagnose(at: type, "an optional cannot wrap an optional (T??); the definition format has one nullable shape", id: "double-optional")
                return nil
            }
            guard let inner = typeExpression(optional.wrappedType) else { return nil }
            return "{\"anyOf\":[" + inner + ",{\"type\":\"null\"}]}"
        }
        if let array = type.as(ArrayTypeSyntax.self) {
            guard let element = typeExpression(array.element) else { return nil }
            return "{\"type\":\"array\",\"items\":" + element + "}"
        }
        if let dictionary = type.as(DictionaryTypeSyntax.self) {
            guard dictionary.key.as(IdentifierTypeSyntax.self)?.name.text == "String" else {
                diagnose(at: type, "a map key must be String", id: "map-key")
                return nil
            }
            guard let value = typeExpression(dictionary.value) else { return nil }
            return "{\"type\":\"object\",\"additionalProperties\":" + value + "}"
        }
        diagnose(at: type, "unsupported type \(type.trimmed.description): the definition format maps scalars, arrays, maps, optionals, and Codable types declared inside the module", id: "unsupported-type")
        return nil
    }

    private func identifierTypeExpression(_ identifier: IdentifierTypeSyntax) -> String? {
        if identifier.genericArgumentClause != nil {
            diagnose(at: identifier, "unsupported type \(identifier.trimmed.description): a generic instantiation has no type expression in the definition format", id: "unsupported-type")
            return nil
        }
        let name = identifier.name.text
        if let scalar = scalarJSONTypes[name] {
            return "{\"type\":\"\(scalar)\"}"
        }
        guard let decl = typeDecls[name] else {
            diagnose(
                at: identifier,
                "unsupported type \(name): not a scalar, and no type of that name is declared inside the module (a macro only sees the declaration it is attached to)",
                id: "unknown-type")
            return nil
        }
        return reference(name: name, decl: decl, at: identifier)
    }

    // MARK: - $defs

    /// The `$ref` to `name`, building its definition the first time. A cycle
    /// through a struct is an error; through a class it is a reference cycle.
    private func reference(name: String, decl: ModuleTypeDecl, at node: some SyntaxProtocol) -> String? {
        let ref = "{\"$ref\":\"#/$defs/" + name + "\"}"
        if defNames.contains(name) {
            if buildingStack.contains(name), !decl.isReference {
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
        defNames.insert(name)
        buildingStack.append(name)
        let json = decl.isRecord ? recordDefinition(decl.decl) : enumDefinition(decl.decl)
        buildingStack.removeLast()
        guard let json else { return nil }
        defFragments.append("\(jsonString(name)):\(json)")
        return ref
    }

    private func recordDefinition(_ decl: any DeclGroupSyntax) -> String? {
        var members: [String] = []
        var required: [String] = []
        for member in decl.memberBlock.members {
            guard let variable = member.decl.as(VariableDeclSyntax.self) else { continue }
            if variable.modifiers.contains(where: { $0.name.text == "static" }) { continue }
            if !variable.attributes.isEmpty {
                diagnose(at: variable, "a property with an attribute (a property wrapper) has no type expression the definition format can describe", id: "wrapped-property")
                return nil
            }
            for binding in variable.bindings {
                if binding.accessorBlock != nil { continue }  // computed: not encoded
                guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self) else {
                    diagnose(at: binding, "only named properties can be members of a record", id: "bad-pattern")
                    return nil
                }
                let name = pattern.identifier.text
                guard isValidNameSegment(name) else {
                    diagnose(at: pattern, "property name \(name) is not one lowerCamelCase segment (spec/method-definitions.md §6)", id: "property-name")
                    return nil
                }
                guard let annotation = binding.typeAnnotation else {
                    diagnose(at: pattern, "property \(name) has no explicit type; the macro needs an annotation to describe it", id: "property-type")
                    return nil
                }
                let type = annotation.type
                // An optional member is absent when nil (§7), so its type
                // expression is the wrapped type and its name is not required.
                let memberType = type.as(OptionalTypeSyntax.self)?.wrappedType ?? type
                guard let expr = typeExpression(memberType) else { return nil }
                members.append("\(jsonString(name)):\(expr)")
                if type.as(OptionalTypeSyntax.self) == nil {
                    required.append(name)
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

    private func enumDefinition(_ decl: any DeclGroupSyntax) -> String? {
        guard let kind = rawKind(of: decl) else {
            diagnose(at: decl, "an enum used in a definition file must declare a String or integer raw type, so its cases have wire values", id: "enum-raw")
            return nil
        }
        var values: [String] = []
        var seen = Set<String>()
        var caseCount = 0
        for member in decl.memberBlock.members {
            guard let caseDecl = member.decl.as(EnumCaseDeclSyntax.self) else { continue }
            for element in caseDecl.elements {
                caseCount += 1
                let caseName = element.name.text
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
                        value = segment.content.text
                    } else {
                        value = caseName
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

    private func diagnose(at node: some SyntaxProtocol, _ message: String, id: String) {
        failed = true
        diagnoseSlimBridge(context, at: node, message, id: id)
    }
}