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

        // MARK: - Conditional compilation

        // A macro cannot evaluate `#if`: the plugin runs without the target's
        // build configuration, so which branch is active is unknown here. A
        // conditional block that declares part of the wire surface — a nested
        // type, a typealias (whose name can shadow a scalar), or a function
        // carrying one of the declaration macros — would make the described
        // shape depend on the configuration: diagnose it instead of silently
        // describing one branch. A block holding only plain helpers does not
        // change the shape and stays. The walks below skip the block either
        // way; the definition walks in `MethodDefinitionBuilder` diagnose a
        // conditional member inside a record, an enum, or `CodingKeys`.
        for member in declaration.memberBlock.members {
            guard let conditional = member.decl.as(IfConfigDeclSyntax.self),
                  conditionalBlockAffectsWireShape(conditional) else { continue }
            diagnoseSlimBridge(
                context, at: conditional, conditionalDeclarationMessage, id: "conditional-declaration")
            failed = true
        }

        // MARK: - The nested types

        var typeDecls: [String: ModuleTypeDecl] = [:]
        var aliasNames: Set<String> = []
        var moduleAliasTargets: [String: TypeSyntax] = [:]
        for member in declaration.memberBlock.members {
            let typeName: String
            let collected: ModuleTypeDecl
            if let structDecl = member.decl.as(StructDeclSyntax.self) {
                typeName = unescapedIdentifier(structDecl.name.text)
                collected = ModuleTypeDecl(isRecord: true, isReference: false, decl: structDecl)
            } else if let classDecl = member.decl.as(ClassDeclSyntax.self) {
                typeName = unescapedIdentifier(classDecl.name.text)
                collected = ModuleTypeDecl(isRecord: true, isReference: true, decl: classDecl)
            } else if let enumDecl = member.decl.as(EnumDeclSyntax.self) {
                typeName = unescapedIdentifier(enumDecl.name.text)
                collected = ModuleTypeDecl(isRecord: false, isReference: true, decl: enumDecl)
            } else if let aliasDecl = member.decl.as(TypeAliasDeclSyntax.self) {
                // The alias is not a type the definition file can describe;
                // a use of its name is diagnosed in the builder. Compared
                // bare: a backticked alias names the type the bare uses
                // refer to. The initializer is kept for the witness check's
                // alias-chain resolution (see `namesCodingProtocol`).
                let aliasName = unescapedIdentifier(aliasDecl.name.text)
                aliasNames.insert(aliasName)
                moduleAliasTargets[aliasName] = aliasDecl.initializer.value
                continue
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

        // The module type's own @MainActor qualifier: a synchronous method
        // inherits its isolation, the generated binding must preserve it
        // (SE-0316 rejects the conversion that drops a global actor from a
        // function type), and the metadata witnesses must be `nonisolated`
        // to satisfy the protocol's non-isolated requirements without
        // crossing into isolated code.
        var typeActorQualifier = ""
        for attribute in declaration.attributes {
            guard let attribute = attribute.as(AttributeSyntax.self) else { continue }
            if macroAttributeName(of: attribute) == "MainActor" {
                typeActorQualifier = attribute.trimmed.description + " "
                break
            }
        }

        for member in declaration.memberBlock.members {
            // The declaration macros apply to functions: an attribute on
            // any other member (a property, a typealias, a nested type)
            // would otherwise be skipped silently, and the module would
            // build with no registration for the name the attribute
            // promises, so a call answers -32601.
            if let attribute = misplacedDeclarationMacroAttribute(on: member.decl) {
                let attributeName = macroAttributeName(of: attribute)
                diagnoseSlimBridge(
                    context, at: attribute,
                    "@\(attributeName) applies to a function: the generated handler forwards the call to the declared function, so on this declaration nothing is registered for the name and a call answers -32601",
                    id: "attribute-on-non-function")
                failed = true
                continue
            }
            guard let function = member.decl.as(FunctionDeclSyntax.self) else { continue }
            let isStatic = function.modifiers.contains(where: { $0.name.text == "static" })
            // An availability attribute on a handler: the generated
            // registration references the handler from an
            // availability-unchecked context, and the macro cannot compare
            // the attribute with the app's deployment target — a restriction
            // below it fails the build even when the setup code guards its
            // call to register(on:). Diagnose at the declaration rather than
            // emit code that may not compile. An event's declared function
            // is never called, so its attributes raise no such reference.
            if hasDeclarationMacroAttribute(function) {
                // An availability attribute on a handler: the generated
                // registration references the handler from an
                // availability-unchecked context, and the macro cannot
                // compare the attribute with the app's deployment target — a
                // restriction below it fails the build even when the setup
                // code guards its call to register(on:). Diagnose at the
                // declaration rather than emit code that may not compile.
                // Both scans walk the conditional attribute blocks: `#if`
                // may surround the attribute, and the macro cannot evaluate
                // which branch is active. An event's declared function is
                // never called, so its attributes raise no reference.
                if namedAttribute("SlimBridgeEvent", in: function.attributes) == nil,
                   let available = namedAttribute("available", in: function.attributes) {
                    diagnoseSlimBridge(
                        context, at: available,
                        "@SlimBridgeMethod handlers cannot carry availability attributes: the generated registration references the handler from an availability-unchecked context, and the macro cannot compare the attribute with the app's deployment target — a restriction below it fails the build. Remove the attribute so the handler is available wherever the module is, or register the method by hand",
                        id: "handler-availability")
                    failed = true
                }
            }
            for element in function.attributes {
                if let conditional = element.as(IfConfigDeclSyntax.self) {
                    // `#if` may surround the attribute itself (verified:
                    // valid Swift, and the block lands in the function's
                    // attribute list, where the declaration-level member
                    // walk never sees it). A declaration macro inside such a
                    // block would register the method only in the active
                    // configuration, while the generated definition is one
                    // fixed file: diagnose instead of silently dropping the
                    // method.
                    if conditionalAttributesCarryDeclarationMacro(conditional) {
                        diagnoseSlimBridge(
                            context, at: conditional, conditionalDeclarationMessage,
                            id: "conditional-declaration")
                        failed = true
                    }
                    continue
                }
                guard let attribute = element.as(AttributeSyntax.self) else { continue }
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
                       !isVoidType(returnClause.type, aliasNames: aliasNames, typeDecls: typeDecls) {
                        resultType = returnClause.type
                    }
                    // The binding preserves a global-actor qualifier: the
                    // unqualified function type loses the isolation, which
                    // Swift 6 rejects (SE-0316). `@MainActor` is the standard
                    // library's global actor; another actor's qualifier
                    // cannot be told from an arbitrary attribute at expansion
                    // time, and such a method's unqualified binding fails to
                    // compile as it does today.
                    var actorQualifier = ""
                    for attribute in function.attributes {
                        guard let attribute = attribute.as(AttributeSyntax.self) else { continue }
                        if macroAttributeName(of: attribute) == "MainActor" {
                            actorQualifier = attribute.trimmed.description + " "
                            break
                        }
                    }
                    if actorQualifier.isEmpty, !typeActorQualifier.isEmpty,
                       !function.modifiers.contains(where: { $0.name.text == "nonisolated" }) {
                        // The method inherits the module type's isolation.
                        actorQualifier = typeActorQualifier
                    }
                    methods.append(CollectedMethod(
                        memberName: memberName,
                        functionName: function.name.text,
                        argumentLabel: parameters.first.flatMap { $0.firstName.text == "_" ? nil : $0.firstName.text },
                        paramsType: parameters.first?.type,
                        resultType: resultType,
                        isAsync: function.signature.effectSpecifiers?.asyncSpecifier != nil,
                        isThrows: function.signature.effectSpecifiers?.throwsClause != nil,
                        isVariadic: parameters.first?.ellipsis != nil,
                        actorQualifier: actorQualifier))
                }
            }
        }

        // MARK: - The definition file

        let builder = MethodDefinitionBuilder(
            context: context, moduleName: moduleName,
            moduleTypeName: declarationName(of: declaration),
            typeDecls: typeDecls, aliasNames: aliasNames,
            moduleAliasTargets: moduleAliasTargets)
        guard let definitionJSON = builder.build(methods: methods, events: events), !failed else {
            return []
        }

        // MARK: - The generated members

        // The generated witnesses name `Swift.String` explicitly: a module
        // may declare a nested record named `String`, which would shadow the
        // unqualified name inside the module and break the string literals.
        // They are `nonisolated` when the module type carries an actor
        // qualifier: an isolated witness cannot satisfy the protocol's
        // non-isolated requirements without crossing into isolated code
        // (SE-0316 conformance isolation).
        let accessPrefix = accessModifier(of: declaration).map { $0 + " " } ?? ""
        let witnessPrefix = typeActorQualifier.isEmpty ? "" : "nonisolated "
        var members: [DeclSyntax] = []
        members.append(DeclSyntax(stringLiteral: """
            \(accessPrefix)\(witnessPrefix)static var moduleName: Swift.String {
                "\(moduleName)"
            }
            """))
        members.append(DeclSyntax(stringLiteral: """
            \(accessPrefix)\(witnessPrefix)static var methodDefinitionJSON: Swift.String {
                \(swiftStringLiteral(definitionJSON))
            }
            """))
        members.append(DeclSyntax(stringLiteral: registerSource(
            methods: methods, moduleName: moduleName, accessPrefix: accessPrefix)))
        for event in events {
            members.append(DeclSyntax(stringLiteral: emitHelperSource(
                for: event, moduleName: moduleName, accessPrefix: accessPrefix, typeDecls: typeDecls)))
        }
        // Every bare scalar spelling the definitions exposed gets a
        // compile-time identity check: a file-scope typealias can shadow the
        // bare name outside the macro's view — the wire follows the shadowed
        // resolution while the definition still advertises the scalar — and
        // the check fails the app's build instead of shipping a definition
        // the wire contradicts. Canonical `Swift.`-qualified spellings cannot
        // be shadowed and are not checked.
        if !builder.exposedScalarNames.isEmpty {
            members.append(DeclSyntax(stringLiteral: scalarIdentityCheckSource(
                names: builder.exposedScalarNames.sorted())))
        }
        return members
    }

    // MARK: - Generated code

    /// The compile-time identity check for the bare scalar spellings the
    /// definitions exposed: each name is assigned to the standard library's
    /// metatype, so a typealias shadowing the name — at file scope, outside
    /// the macro's view, where the wire follows the shadowed resolution —
    /// fails the app's build instead of shipping a definition the wire
    /// contradicts. The wire resolves the same bare spelling everywhere the
    /// definition exposes a scalar — results, params, record members, map
    /// values, and map keys — so the checks cover all of them at once. The
    /// check is internal and never called: it exists only for the compiler.
    private static func scalarIdentityCheckSource(names: [String]) -> String {
        let checks = names.map { "let _: Swift.\($0).Type = \($0).self" }.joined(separator: "\n")
        return """
            private static func verifyScalarSpelling() {
            \(checks)
            }
            """
    }

    /// The `register(on:)` function: one `bridge.register` call per method, in
    /// declaration order, each forwarding to the declared static function.
    /// The runtime type in the signature is qualified with the module name:
    /// a module may declare a nested record named `Bridge`, which would
    /// shadow the unqualified name inside the module. The rollback array is
    /// `Swift.String` for the same reason; the handler closure keeps the
    /// declared result type, which resolves inside the module as written.
    /// Each call binds the declared function to its own function type before
    /// calling it, so an unannotated async counterpart cannot win overload
    /// resolution inside the async closure (SE-0296).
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
            // The binding references the compound name — `Self.echo(input:)`
            // or `Self.echo(_:)`: a function value takes unlabeled arguments,
            // so the call is `invoke(params)`, and a bare reference is
            // ambiguous when another label converts to the same function
            // type. A parameter-less method has no compound form and binds
            // bare. The reference is qualified with `Self.`: a method may be
            // named `bridge` or `params`, the names the generated code binds
            // locally, and an unqualified name would resolve to those.
            var reference = "Self.\(method.functionName)"
            if let paramsType = method.paramsType {
                parameterList = "(params: \(paramsType.trimmed))"
                argument = "(params)"
                if let label = method.argumentLabel {
                    reference += "(\(label):)"
                } else {
                    reference += "(_:)"
                }
            }
            var result = ""
            if let resultType = method.resultType {
                result = " -> \(resultType.trimmed)"
            }
            // The call binds the reference to the annotated declaration's
            // own function type before calling it: an unannotated async
            // counterpart would otherwise win overload resolution inside the
            // async closure (SE-0296 prefers the async overload), and the
            // generated call — marked `await` only when the annotated method
            // is async — would fail to compile. The binding converts only to
            // the annotated method's type, so the generated handler always
            // forwards to it. The result-less binding types as `()`: a module
            // may shadow the name `Void` with a record of its own.
            var invokeType = method.actorQualifier + "("
            if let paramsType = method.paramsType {
                invokeType += paramsType.trimmed.description
                // A variadic declaration's function type carries the
                // ellipsis; the wire still delivers exactly one params
                // record, which the call below forwards as the single
                // variadic element.
                if method.isVariadic {
                    invokeType += "..."
                }
            }
            invokeType += ")"
            if method.isAsync { invokeType += " async" }
            if method.isThrows { invokeType += " throws" }
            if let resultType = method.resultType {
                invokeType += " -> \(resultType.trimmed)"
            } else {
                invokeType += " -> ()"
            }
            var callPrefix = ""
            if method.isThrows { callPrefix += "try " }
            // The isolating call of an actor-qualified synchronous function
            // hops actors: the async closure awaits it like an async call.
            if method.isAsync || !method.actorQualifier.isEmpty { callPrefix += "await " }
            let call = method.resultType != nil
                ? "return \(callPrefix)invoke\(argument)"
                : "\(callPrefix)invoke\(argument)"
            blocks.append("""
                try bridge.register("\(fullName)") { \(parameterList) async throws\(result) in
                    let invoke: \(invokeType) = \(reference)
                    \(call)
                }
                installed.append("\(fullName)")
                """)
        }
        guard !blocks.isEmpty else {
            return """
                @MainActor \(accessPrefix)static func register(on bridge: SlimBridge.Bridge) throws {
                }
                """
        }
        let body = blocks.joined(separator: "\n")
        return """
            @MainActor \(accessPrefix)static func register(on bridge: SlimBridge.Bridge) throws {
            var installed: [Swift.String] = []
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
    /// the helper is the API. The runtime types are qualified with the module
    /// name: a module may declare nested records named `Bridge` or
    /// `JSONValue`, which would shadow the unqualified names inside the
    /// module.
    private static func emitHelperSource(
        for event: CollectedEvent, moduleName: String, accessPrefix: String,
        typeDecls: [String: ModuleTypeDecl]
    ) -> String {
        let fullName = moduleName + "." + event.memberName
        let helperName = "emit" + event.memberName.prefix(1).uppercased() + event.memberName.dropFirst()
        if let payloadType = event.payloadType {
            let access = emitHelperAccess(
                payloadType: payloadType, typeDecls: typeDecls, accessPrefix: accessPrefix)
            return """
                @MainActor \(access)static func \(helperName)(on bridge: SlimBridge.Bridge, _ data: \(payloadType.trimmed)) throws {
                    let encoded = try SlimBridge.JSONValue.encode(data)
                    try bridge.emit("\(fullName)", data: encoded)
                }
                """
        }
        return """
            @MainActor \(accessPrefix)static func \(helperName)(on bridge: SlimBridge.Bridge) throws {
                try bridge.emit("\(fullName)")
            }
            """
    }

    /// The access of a generated emit helper that takes a payload: the
    /// module's own access, narrowed by every module-declared type the payload
    /// exposes. Swift rejects a declaration whose signature exposes a type
    /// less visible than itself — a `fileprivate` helper cannot take a
    /// `private` payload, a `public` helper an `internal` one — so the helper
    /// takes the narrower of the two. A payload of scalars, arrays, maps, and
    /// optionals of them imposes no bound beyond the module's own access.
    private static func emitHelperAccess(
        payloadType: TypeSyntax, typeDecls: [String: ModuleTypeDecl], accessPrefix: String
    ) -> String {
        var level = accessLevel(ofModifierText: accessPrefix.trimmingCharacters(in: .whitespaces))
        var names: Set<String> = []
        collectTypeNames(payloadType, into: &names)
        for name in names.sorted() {
            if let decl = typeDecls[name] {
                level = min(level, accessLevel(ofModifiers: decl.decl.modifiers))
            }
        }
        switch level {
        case 0: return "private "
        case 1: return "fileprivate "
        case 3: return "package "
        case 4, 5: return "public "
        default: return ""
        }
    }

    /// The access level of a declaration from one modifier's text: `""` is the
    /// implicit internal. The levels match Swift's order, narrowest first:
    /// private, fileprivate, internal, package, public, open.
    private static func accessLevel(ofModifierText text: String) -> Int {
        switch text {
        case "private": return 0
        case "fileprivate": return 1
        case "package": return 3
        case "public", "open": return 4
        default: return 2
        }
    }

    /// The access level of a declaration from its modifiers: the explicit one,
    /// or internal when it declares none.
    private static func accessLevel(ofModifiers modifiers: DeclModifierListSyntax) -> Int {
        let texts = modifiers.map(\.name.text)
        for (level, candidate) in ["private", "fileprivate", "internal", "package", "public", "open"].enumerated() {
            if texts.contains(candidate) { return level }
        }
        return 2
    }

    /// The names of the identifier types `type` mentions, looking through
    /// optionals, arrays, and maps: those wrappers do not change what the
    /// helper's signature exposes. Compared bare: a backticked reference
    /// names the type the bare declaration declares, and the access lookup
    /// keys the bare names (see `emitHelperAccess`).
    private static func collectTypeNames(_ type: TypeSyntax, into names: inout Set<String>) {
        if let identifier = type.as(IdentifierTypeSyntax.self) {
            names.insert(unescapedIdentifier(identifier.name.text))
        } else if let optional = type.as(OptionalTypeSyntax.self) {
            collectTypeNames(optional.wrappedType, into: &names)
        } else if let array = type.as(ArrayTypeSyntax.self) {
            collectTypeNames(array.element, into: &names)
        } else if let dictionary = type.as(DictionaryTypeSyntax.self) {
            collectTypeNames(dictionary.value, into: &names)
        }
    }

    // MARK: - Declaration facts

    private static func isSupportedTypeDeclaration(_ declaration: some DeclGroupSyntax) -> Bool {
        declaration.is(StructDeclSyntax.self)
            || declaration.is(ClassDeclSyntax.self)
            || declaration.is(EnumDeclSyntax.self)
            || declaration.is(ActorDeclSyntax.self)
    }

    /// The module type's own bare name: `namesType` in the builder resolves a
    /// witness spelling qualified with it (`S.Code`) through the module's
    /// aliases.
    private static func declarationName(of declaration: some DeclGroupSyntax) -> String {
        if let structDecl = declaration.as(StructDeclSyntax.self) {
            return unescapedIdentifier(structDecl.name.text)
        }
        if let classDecl = declaration.as(ClassDeclSyntax.self) {
            return unescapedIdentifier(classDecl.name.text)
        }
        if let enumDecl = declaration.as(EnumDeclSyntax.self) {
            return unescapedIdentifier(enumDecl.name.text)
        }
        if let actorDecl = declaration.as(ActorDeclSyntax.self) {
            return unescapedIdentifier(actorDecl.name.text)
        }
        return ""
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

    /// Whether the return clause declares no result: `Void` or the empty
    /// tuple. A `Void` shadowed inside the module — a typealias or a nested
    /// type of that name — is not the standard library's `Void`: Swift
    /// resolves the name to the shadowing declaration, so the method has a
    /// result the definition must describe (or the shadowing use is
    /// diagnosed in the builder). Route it through the type resolver instead
    /// of dropping the result and advertising `null`.
    private static func isVoidType(
        _ type: TypeSyntax, aliasNames: Set<String>, typeDecls: [String: ModuleTypeDecl]
    ) -> Bool {
        if let identifier = type.as(IdentifierTypeSyntax.self), identifier.name.text == "Void" {
            return !aliasNames.contains("Void") && typeDecls["Void"] == nil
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

    /// Whether a conditional compilation block in the module's member list
    /// declares part of the wire surface: a nested type or typealias (a
    /// record, an enum, or a name that can shadow a scalar), or a function
    /// carrying one of the declaration macros. A block holding only plain
    /// helpers does not change the described shape. A nested conditional
    /// block is walked the same way: a declaration under two nested blocks
    /// would otherwise be seen by neither this check nor the collectors.
    private static func conditionalBlockAffectsWireShape(_ decl: IfConfigDeclSyntax) -> Bool {
        for clause in decl.clauses {
            guard case .decls(let members) = clause.elements else { continue }
            for member in members {
                if let nested = member.decl.as(IfConfigDeclSyntax.self) {
                    if conditionalBlockAffectsWireShape(nested) { return true }
                    continue
                }
                if member.decl.is(StructDeclSyntax.self)
                    || member.decl.is(ClassDeclSyntax.self)
                    || member.decl.is(EnumDeclSyntax.self)
                    || member.decl.is(ActorDeclSyntax.self)
                    || member.decl.is(TypeAliasDeclSyntax.self) {
                    return true
                }
                if let function = member.decl.as(FunctionDeclSyntax.self),
                   hasDeclarationMacroAttribute(function) {
                    return true
                }
            }
        }
        return false
    }

    /// Whether the function carries one of the declaration macros, looking
    /// through conditional compilation blocks.
    private static func hasDeclarationMacroAttribute(_ function: FunctionDeclSyntax) -> Bool {
        declarationMacroAttribute(in: function.attributes) != nil
    }

    /// The declaration-macro attribute in `attributes`, looking through
    /// conditional compilation blocks: `#if` may surround the attribute
    /// itself, and the block lands in the attribute list as an
    /// `IfConfigDeclSyntax` element.
    private static func declarationMacroAttribute(in attributes: AttributeListSyntax) -> AttributeSyntax? {
        for element in attributes {
            if let conditional = element.as(IfConfigDeclSyntax.self) {
                if let found = declarationMacroAttribute(inConditional: conditional) { return found }
                continue
            }
            guard let attribute = element.as(AttributeSyntax.self) else { continue }
            let name = macroAttributeName(of: attribute)
            if name == "SlimBridgeMethod" || name == "SlimBridgeEvent" { return attribute }
        }
        return nil
    }

    /// The declaration-macro attribute in any branch of a conditional block
    /// in an attribute list.
    private static func declarationMacroAttribute(inConditional block: IfConfigDeclSyntax) -> AttributeSyntax? {
        for clause in block.clauses {
            guard case .attributes(let list)? = clause.elements else { continue }
            if let found = declarationMacroAttribute(in: list) { return found }
        }
        return nil
    }

    /// Whether a conditional block in an attribute list carries one of the
    /// declaration macros in any of its branches: the macro cannot evaluate
    /// `#if`, so the registration the attribute would promise depends on the
    /// build configuration (see the method walk).
    private static func conditionalAttributesCarryDeclarationMacro(_ block: IfConfigDeclSyntax) -> Bool {
        declarationMacroAttribute(inConditional: block) != nil
    }

    /// The first attribute with the given name in `attributes`, looking
    /// through conditional compilation blocks: `#if` may surround the
    /// attribute itself, and the macro cannot evaluate which branch is
    /// active.
    private static func namedAttribute(_ name: String, in attributes: AttributeListSyntax) -> AttributeSyntax? {
        for element in attributes {
            if let conditional = element.as(IfConfigDeclSyntax.self) {
                if let found = namedAttribute(name, inConditional: conditional) { return found }
                continue
            }
            guard let attribute = element.as(AttributeSyntax.self) else { continue }
            if macroAttributeName(of: attribute) == name { return attribute }
        }
        return nil
    }

    /// The first attribute with the given name in any branch of a conditional
    /// block in an attribute list.
    private static func namedAttribute(_ name: String, inConditional block: IfConfigDeclSyntax) -> AttributeSyntax? {
        for clause in block.clauses {
            guard case .attributes(let list)? = clause.elements else { continue }
            if let found = namedAttribute(name, in: list) { return found }
        }
        return nil
    }

    /// The declaration-macro attribute on a member that is not a function:
    /// `@SlimBridgeMethod` and `@SlimBridgeEvent` generate a handler that
    /// forwards to the declared function, so the attribute on a property, a
    /// typealias, or a nested type promises a registration that is never
    /// generated. A function is handled by the caller's own rules, and a
    /// member without one of the attributes gives `nil`.
    private static func misplacedDeclarationMacroAttribute(on member: DeclSyntax) -> AttributeSyntax? {
        let attributes: AttributeListSyntax?
        if let variable = member.as(VariableDeclSyntax.self) {
            attributes = variable.attributes
        } else if let alias = member.as(TypeAliasDeclSyntax.self) {
            attributes = alias.attributes
        } else if let structDecl = member.as(StructDeclSyntax.self) {
            attributes = structDecl.attributes
        } else if let classDecl = member.as(ClassDeclSyntax.self) {
            attributes = classDecl.attributes
        } else if let enumDecl = member.as(EnumDeclSyntax.self) {
            attributes = enumDecl.attributes
        } else if let actorDecl = member.as(ActorDeclSyntax.self) {
            attributes = actorDecl.attributes
        } else {
            attributes = nil
        }
        guard let attributes else { return nil }
        return declarationMacroAttribute(in: attributes)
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