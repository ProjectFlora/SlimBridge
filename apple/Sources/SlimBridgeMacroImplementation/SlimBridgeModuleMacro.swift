//
// `@SlimBridgeModule("name")`: declares a type as a bridge module (issue
// #54). The macro adds the registration function, the typed event emit
// helpers, and the two `SlimBridgeModule` witnesses (with the module's method
// definition JSON) to the type it decorates.
//
// Everything is generated here, from the declaration the macro is attached to:
// a macro only sees that declaration, so the methods, events, and the types
// they use must be declared inside the module type. The checks and the
// definition JSON live in `MethodDefinitionBuilder`; this file collects the
// declarations and writes the generated code.
//

import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

public struct SlimBridgeModuleMacro: MemberMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        var failed = false

        // MARK: - The declaration

        guard isSupportedTypeDeclaration(declaration) else {
            diagnoseSlimBridge(
                context, at: declaration,
                "@SlimBridgeModule can only be applied to a struct, class, enum, or actor: it generates static members of the type",
                id: "bad-declaration")
            return []
        }
        if hasGenericParameters(declaration) {
            diagnoseSlimBridge(
                context, at: declaration,
                "a module type cannot be generic: the generated members are static and the definition file describes one fixed shape",
                id: "generic-module")
            return []
        }

        // MARK: - The module name

        let moduleName: String
        switch stringArgument(of: node) {
        case .absent, .invalid:
            diagnoseSlimBridge(
                context, at: node,
                "@SlimBridgeModule takes the module name as a string literal argument: @SlimBridgeModule(\"math\")",
                id: "module-name-missing")
            return []
        case .value(let name):
            if name == reservedModule {
                diagnoseSlimBridge(
                    context, at: node,
                    "the module \"slimbridge\" is reserved for the protocol itself (protocol §8)",
                    id: "module-reserved")
                return []
            }
            guard isValidNameSegment(name) else {
                diagnoseSlimBridge(
                    context, at: node,
                    "the module name \"\(name)\" is not one lowerCamelCase segment (protocol §8)",
                    id: "module-name")
                return []
            }
            moduleName = name
        }

        // MARK: - The nested types

        var typeDecls: [String: ModuleTypeDecl] = [:]
        for member in declaration.memberBlock.members {
            let typeName: String
            let collected: ModuleTypeDecl
            if let structDecl = member.decl.as(StructDeclSyntax.self) {
                typeName = structDecl.name.text
                collected = ModuleTypeDecl(isRecord: true, isReference: false, decl: structDecl)
            } else if let classDecl = member.decl.as(ClassDeclSyntax.self) {
                typeName = classDecl.name.text
                collected = ModuleTypeDecl(isRecord: true, isReference: true, decl: classDecl)
            } else if let enumDecl = member.decl.as(EnumDeclSyntax.self) {
                typeName = enumDecl.name.text
                collected = ModuleTypeDecl(isRecord: false, isReference: true, decl: enumDecl)
            } else {
                continue
            }
            if typeDecls[typeName] != nil {
                diagnoseSlimBridge(
                    context, at: member.decl,
                    "two nested types are both named \"\(typeName)\": a module cannot tell them apart",
                    id: "duplicate-type")
                failed = true
                continue
            }
            typeDecls[typeName] = collected
        }

        // MARK: - The methods and events

        var methods: [CollectedMethod] = []
        var events: [CollectedEvent] = []
        var methodNames = Set<String>()
        var eventNames = Set<String>()

        for member in declaration.memberBlock.members {
            guard let function = member.decl.as(FunctionDeclSyntax.self) else { continue }
            let isStatic = function.modifiers.contains(where: { $0.name.text == "static" })
            for attribute in function.attributes {
                guard let attribute = attribute.as(AttributeSyntax.self) else { continue }
                let attributeName = macroAttributeName(of: attribute)
                let isEvent = attributeName == "SlimBridgeEvent"
                guard isEvent || attributeName == "SlimBridgeMethod" else { continue }
                let kind = isEvent ? "event" : "method"

                if !isStatic {
                    diagnoseSlimBridge(
                        context, at: attribute,
                        "@SlimBridge\(isEvent ? "Event" : "Method") must be applied to a static function: the generated handler is a @Sendable closure and captures no instance",
                        id: "not-static")
                    failed = true
                    continue
                }

                let memberName: String
                switch stringArgument(of: attribute) {
                case .absent:
                    // The implicit member name is the bare identifier: the
                    // wire name follows the §8 segment rule, and the generated
                    // call keeps the function's source spelling (with its
                    // escaping) through `functionName`, which is how Swift
                    // names the call.
                    memberName = unescapedIdentifier(function.name.text)
                case .value(let name):
                    memberName = name
                case .invalid:
                    diagnoseSlimBridge(
                        context, at: attribute,
                        "the name argument of @SlimBridge\(isEvent ? "Event" : "Method") must be a plain string literal",
                        id: "name-argument")
                    failed = true
                    continue
                }
                guard isValidNameSegment(memberName) else {
                    diagnoseSlimBridge(
                        context, at: attribute,
                        "the member name \"\(memberName)\" is not one lowerCamelCase segment (protocol §8)",
                        id: "member-name")
                    failed = true
                    continue
                }
                let fullName = moduleName + "." + memberName
                guard fullName.utf8.count <= 128 else {
                    diagnoseSlimBridge(
                        context, at: attribute,
                        "the name \"\(fullName)\" is longer than 128 characters (protocol §8)",
                        id: "name-length")
                    failed = true
                    continue
                }

                let parameters = function.signature.parameterClause.parameters
                guard parameters.count <= 1 else {
                    diagnoseSlimBridge(
                        context, at: function,
                        "a bridge \(kind) takes at most one parameter: the \(isEvent ? "payload" : "params") value",
                        id: "parameter-count")
                    failed = true
                    continue
                }

                if isEvent {
                    guard eventNames.insert(memberName).inserted else {
                        diagnoseSlimBridge(
                            context, at: attribute,
                            "the event \"\(fullName)\" is declared more than once",
                            id: "duplicate-member")
                        failed = true
                        continue
                    }
                    events.append(CollectedEvent(
                        memberName: memberName,
                        payloadType: parameters.first?.type))
                } else {
                    guard methodNames.insert(memberName).inserted else {
                        diagnoseSlimBridge(
                            context, at: attribute,
                            "the method \"\(fullName)\" is declared more than once",
                            id: "duplicate-member")
                        failed = true
                        continue
                    }
                    var resultType: TypeSyntax?
                    if let returnClause = function.signature.returnClause,
                       !isVoidType(returnClause.type) {
                        resultType = returnClause.type
                    }
                    methods.append(CollectedMethod(
                        memberName: memberName,
                        functionName: function.name.text,
                        argumentLabel: parameters.first.flatMap { $0.firstName.text == "_" ? nil : $0.firstName.text },
                        paramsType: parameters.first?.type,
                        resultType: resultType,
                        isAsync: function.signature.effectSpecifiers?.asyncSpecifier != nil,
                        isThrows: function.signature.effectSpecifiers?.throwsClause != nil))
                }
            }
        }

        // MARK: - The definition file

        let builder = MethodDefinitionBuilder(
            context: context, moduleName: moduleName, typeDecls: typeDecls)
        guard let definitionJSON = builder.build(methods: methods, events: events), !failed else {
            return []
        }

        // MARK: - The generated members

        let accessPrefix = accessModifier(of: declaration).map { $0 + " " } ?? ""
        var members: [DeclSyntax] = []
        members.append(DeclSyntax(stringLiteral: """
            \(accessPrefix)static var moduleName: String {
                "\(moduleName)"
            }
            """))
        members.append(DeclSyntax(stringLiteral: """
            \(accessPrefix)static var methodDefinitionJSON: String {
                \(swiftStringLiteral(definitionJSON))
            }
            """))
        members.append(DeclSyntax(stringLiteral: registerSource(
            methods: methods, moduleName: moduleName, accessPrefix: accessPrefix)))
        for event in events {
            members.append(DeclSyntax(stringLiteral: emitHelperSource(
                for: event, moduleName: moduleName, accessPrefix: accessPrefix)))
        }
        return members
    }

    // MARK: - Generated code

    /// The `register(on:)` function: one `bridge.register` call per method, in
    /// declaration order, each forwarding to the declared static function.
    /// The registrations are all-or-nothing: a name that already has a
    /// handler throws partway through the list, and the handlers installed
    /// before it are unregistered again, so the bridge stays as it was before
    /// the call and the caller can fix the conflict and register the module
    /// once more. Without the rollback the earlier handlers stay callable,
    /// and a retry fails on the first handler the call had already installed.
    private static func registerSource(
        methods: [CollectedMethod], moduleName: String, accessPrefix: String
    ) -> String {
        var blocks: [String] = []
        for method in methods {
            let fullName = moduleName + "." + method.memberName
            var parameterList = "()"
            var argument = "()"
            if let paramsType = method.paramsType {
                parameterList = "(params: \(paramsType.trimmed))"
                if let label = method.argumentLabel {
                    argument = "(\(label): params)"
                } else {
                    argument = "(params)"
                }
            }
            var result = ""
            if let resultType = method.resultType {
                result = " -> \(resultType.trimmed)"
            }
            var callPrefix = ""
            if method.isAsync { callPrefix = method.isThrows ? "try await " : "await " }
            else if method.isThrows { callPrefix = "try " }
            // The call is qualified with `Self.`: a method may be named
            // `bridge` or `params`, the names the generated code binds
            // locally, and an unqualified call would resolve to those.
            blocks.append("""
                try bridge.register("\(fullName)") { \(parameterList) async throws\(result) in
                    \(callPrefix)Self.\(method.functionName)\(argument)
                }
                installed.append("\(fullName)")
                """)
        }
        guard !blocks.isEmpty else {
            return """
                @MainActor \(accessPrefix)static func register(on bridge: Bridge) throws {
                }
                """
        }
        let body = blocks.joined(separator: "\n")
        return """
            @MainActor \(accessPrefix)static func register(on bridge: Bridge) throws {
            var installed: [String] = []
            do {
            \(body)
            } catch {
            for name in installed {
            bridge.unregister(name)
            }
            throw error
            }
            }
            """
    }

    /// One typed emit helper per event: the declared function is never called,
    /// the helper is the API.
    private static func emitHelperSource(
        for event: CollectedEvent, moduleName: String, accessPrefix: String
    ) -> String {
        let fullName = moduleName + "." + event.memberName
        let helperName = "emit" + event.memberName.prefix(1).uppercased() + event.memberName.dropFirst()
        if let payloadType = event.payloadType {
            return """
                @MainActor \(accessPrefix)static func \(helperName)(on bridge: Bridge, _ data: \(payloadType.trimmed)) throws {
                    let encoded = try JSONValue.encode(data)
                    try bridge.emit("\(fullName)", data: encoded)
                }
                """
        }
        return """
            @MainActor \(accessPrefix)static func \(helperName)(on bridge: Bridge) throws {
                try bridge.emit("\(fullName)")
            }
            """
    }

    // MARK: - Declaration facts

    private static func isSupportedTypeDeclaration(_ declaration: some DeclGroupSyntax) -> Bool {
        declaration.is(StructDeclSyntax.self)
            || declaration.is(ClassDeclSyntax.self)
            || declaration.is(EnumDeclSyntax.self)
            || declaration.is(ActorDeclSyntax.self)
    }

    private static func hasGenericParameters(_ declaration: some DeclGroupSyntax) -> Bool {
        if let decl = declaration.as(StructDeclSyntax.self) { return decl.genericParameterClause != nil }
        if let decl = declaration.as(ClassDeclSyntax.self) { return decl.genericParameterClause != nil }
        if let decl = declaration.as(EnumDeclSyntax.self) { return decl.genericParameterClause != nil }
        if let decl = declaration.as(ActorDeclSyntax.self) { return decl.genericParameterClause != nil }
        return false
    }

    /// The type's own access level, for the generated members: `open` becomes
    /// `public`, because a static member cannot be `open`. `private` becomes
    /// `fileprivate`: a file-scope `private` type is nameable by declarations
    /// elsewhere in the same file, but its `private` members are not
    /// accessible to them, so the generated helpers would be unreachable from
    /// exactly the callers the type's own visibility allows. (For a `private`
    /// type nested in another type, `fileprivate` is no wider in effect: the
    /// type itself bounds what callers can name.) No explicit level gives
    /// `""` (internal).
    private static func accessModifier(of declaration: some DeclGroupSyntax) -> String? {
        let texts = declaration.modifiers.map(\.name.text)
        for candidate in ["public", "package", "internal", "fileprivate"] {
            if texts.contains(candidate) { return candidate }
        }
        if texts.contains("private") { return "fileprivate" }
        if texts.contains("open") { return "public" }
        return nil
    }

    private static func isVoidType(_ type: TypeSyntax) -> Bool {
        if let identifier = type.as(IdentifierTypeSyntax.self), identifier.name.text == "Void" {
            return true
        }
        if let tuple = type.as(TupleTypeSyntax.self), tuple.elements.isEmpty { return true }
        return false
    }

    /// The macro's name in an attribute: the last component of its (possibly
    /// module-qualified) name.
    private static func macroAttributeName(of attribute: AttributeSyntax) -> String {
        if let identifier = attribute.attributeName.as(IdentifierTypeSyntax.self) {
            return identifier.name.text
        }
        let text = attribute.attributeName.trimmed.description
        guard let last = text.split(separator: ".").last else { return text }
        return last.trimmingCharacters(in: .whitespaces)
    }
}

/// The single string-literal argument of an attribute, for the macros whose
/// name argument is optional.
private enum StringArgument {
    case absent
    case value(String)
    case invalid
}

private func stringArgument(of attribute: AttributeSyntax) -> StringArgument {
    guard let arguments = attribute.arguments else { return .absent }
    switch arguments {
    case .argumentList(let list):
        guard list.count == 1, let only = list.first, only.label == nil else { return .invalid }
        return plainString(only.expression)
    case .string(let literal):
        return plainString(literal)
    default:
        return .invalid
    }
}

/// The value of a plain single-segment string literal.
private func plainString(_ node: some SyntaxProtocol) -> StringArgument {
    guard let literal = node.as(StringLiteralExprSyntax.self),
          literal.segments.count == 1,
          let segment = literal.segments.first?.as(StringSegmentSyntax.self) else { return .invalid }
    return .value(segment.content.text)
}