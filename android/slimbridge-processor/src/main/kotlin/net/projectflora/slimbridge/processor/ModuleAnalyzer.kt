//
// The analyzer of one declared module: its symbols become a [ModuleModel]
// (the methods, events, and named types the definition file describes), with
// every invalid name, placement, shape, or type reported as a compile-time
// diagnostic. A module with any diagnostic generates no code: the processor
// skips it, and the build fails.
//
// The diagnostics mirror the Swift macros' (apple/Sources/SlimBridgeMacro-
// Implementation): every one is an error, phrased for the declaration it is
// reported at.
//

package net.projectflora.slimbridge.processor

import com.google.devtools.ksp.processing.KSPLogger
import com.google.devtools.ksp.symbol.KSAnnotated
import com.google.devtools.ksp.symbol.KSAnnotation
import com.google.devtools.ksp.symbol.KSClassDeclaration
import com.google.devtools.ksp.symbol.KSDeclaration
import com.google.devtools.ksp.symbol.KSFunctionDeclaration
import com.google.devtools.ksp.symbol.KSNode
import com.google.devtools.ksp.symbol.KSType
import com.google.devtools.ksp.symbol.ClassKind
import com.google.devtools.ksp.symbol.Modifier

/**
 * The diagnostics of one analysis. Every diagnostic is an error: a module
 * whose analysis reports one generates no code (the analyzer returns null
 * for it).
 */
internal class Diagnostics(private val logger: KSPLogger) {
    private fun error(message: String, symbol: KSNode?) {
        logger.error(message, symbol)
    }

    fun moduleNotObject(symbol: KSNode) =
        error("@SlimBridgeModule must annotate an object: the generated handlers capture no instance", symbol)

    fun moduleNotNameable(symbol: KSNode) =
        error(
            "the module must not be private or local: the generated file is a different file and cannot name it",
            symbol,
        )

    fun functionNotCallable(symbol: KSNode) =
        error(
            "the annotated function must not be private or protected: the generated file is a different file and cannot call it",
            symbol,
        )

    fun functionHasExtensionReceiver(symbol: KSNode) =
        error(
            "the annotated method must not be a member extension: the generated handler calls it without a receiver",
            symbol,
        )

    fun functionHasTypeParameters(symbol: KSNode) =
        error(
            "the annotated method must not declare type parameters: the generated call has no type arguments, so the compiler cannot infer them",
            symbol,
        )

    fun functionHasVarargParameter(symbol: KSNode) =
        error(
            "the annotated method must not declare a vararg parameter: the generated call passes a single value, " +
                "and Kotlin overload resolution selects an unannotated non-vararg overload when the object declares one",
            symbol,
        )

    fun moduleNameInvalid(name: String, symbol: KSNode) =
        error(
            "\"$name\" is not a valid module name: one lowerCamelCase segment, and never \"slimbridge\" (protocol section 8)",
            symbol,
        )

    fun nonConstantAnnotationArgument(symbol: KSNode) =
        error("the annotation argument must be a compile-time constant", symbol)

    fun notAFunction(symbol: KSNode) =
        error("@SlimBridgeMethod and @SlimBridgeEvent annotate functions", symbol)

    fun outsideModuleObject(symbol: KSNode) =
        error("the annotated function must be a member function of a @SlimBridgeModule object", symbol)

    fun bothMethodAndEvent(symbol: KSNode) =
        error("a function cannot be both a method and an event", symbol)

    fun invalidMemberName(name: String, symbol: KSNode) =
        error("\"$name\" is not a valid member name: one lowerCamelCase segment (protocol section 8)", symbol)

    fun fullNameTooLong(name: String, symbol: KSNode) =
        error("the name \"$name\" is longer than ${NameRules.MAX_NAME_LENGTH} characters (protocol section 8)", symbol)

    fun duplicateMember(name: String, symbol: KSNode, event: Boolean) =
        error(
            if (event) "duplicate event member name \"$name\" (a method and an event may share a name)"
            else "duplicate method member name \"$name\" (a method and an event may share a name)",
            symbol,
        )

    fun duplicateModuleName(name: String, symbol: KSNode) =
        error("the module name \"$name\" is declared more than once in this compilation", symbol)

    fun duplicateGeneratedName(name: String, symbol: KSNode) =
        error(
            "two modules in one package generate the registration name \"$name\": the generated file cannot hold both",
            symbol,
        )

    fun tooManyParameters(symbol: KSNode) =
        error("a bridge function takes no parameter or exactly one", symbol)

    fun eventReturnsValue(symbol: KSNode) =
        error("an event function must return Unit: an event is never answered", symbol)

    fun paramsNotRecordOrMap(symbol: KSNode) =
        error("params must be a record (a data class) or a map: protocol section 4 allows an object only", symbol)

    fun unsupportedType(type: KSType?, note: String?) {
        val symbol = type?.declaration
        error("unsupported type: ${type?.let { renderType(it) } ?: "?"}${note?.let { ": $it" } ?: ""}", symbol)
    }

    fun defName(symbol: KSDeclaration) =
        error(
            "\"${symbol.simpleName.asString()}\" is not a valid \$defs name: PascalCase ASCII, matching ^[A-Z][A-Za-z0-9]*\$ (method-definitions.md section 6)",
            symbol,
        )

    fun conflictingDefName(symbol: KSDeclaration) =
        error(
            "two types named \"${symbol.simpleName.asString()}\" are referenced from one module: the definition file cannot hold both",
            symbol,
        )

    fun recordBodyProperty(symbol: KSDeclaration, property: String) =
        error("a record must describe its data only: the body property \"$property\" has no place in the file", symbol)

    fun tooManyOptionalMembers(symbol: KSDeclaration, count: Int) =
        error(
            "a record has $count optional members: the generated decoder answers every subset of them, " +
                "and more than ${TypeResolver.MAX_OPTIONAL_MEMBERS} do not fit into one method",
            symbol,
        )

    fun recordDecoderTooLarge(symbol: KSDeclaration, required: Int, optional: Int, decoderArgs: Long) =
        error(
            "a record has $required required and $optional optional members: the generated decoder answers every subset of the optional members, " +
                "repeating all $required required arguments in each of the ${1L shl optional} constructor branches, " +
                "and the $decoderArgs constructor arguments do not fit into one method (the bound is ${TypeResolver.MAX_DECODER_ARGS})",
            symbol,
        )

    fun recordMemberName(name: String, symbol: KSDeclaration) =
        error(
            "\"$name\" is not a valid member name for a record property: one lowerCamelCase segment (method-definitions.md section 6)",
            symbol,
        )

    fun recordMemberNotAccessible(name: String, symbol: KSDeclaration) =
        error(
            "the record member \"$name\" must not be private or protected: the generated file is a different file and cannot read it",
            symbol,
        )

    fun recordConstructorNotCallable(symbol: KSDeclaration) =
        error(
            "the record's primary constructor must not be private or protected: the generated file is a different file and cannot construct the record with it",
            symbol,
        )

    fun recordSecondaryConstructor(symbol: KSDeclaration) =
        error(
            "the record's secondary constructor applies to a constructor call the generated decoder emits: the decoder " +
                "calls the primary constructor by named arguments, so an omitted member takes the primary constructor's " +
                "own default, and the compiler may select this constructor for that call instead " +
                "(method-definitions.md section 7)",
            symbol,
        )

    fun namedTypeNotNameable(symbol: KSDeclaration) =
        error(
            "the named type must not be private, protected, or local: the generated file is a different file and cannot name it",
            symbol,
        )

    fun emptyEnum(symbol: KSDeclaration) =
        error("an enum must declare at least one entry", symbol)

    fun enumKindMixed(symbol: KSNode) =
        error("an enum's entries must all be string or all integer wire values", symbol)

    fun enumIntValueMissing(symbol: KSDeclaration) =
        error(
            "an integer enum needs @SlimBridgeEnumIntValue on every entry: an entry's name is not a number",
            symbol,
        )

    fun enumValueMissing(symbol: KSNode) =
        error("the enum entry needs its @SlimBridgeEnumValue or @SlimBridgeEnumIntValue annotation with a constant value", symbol)

    fun enumValuesDuplicated(symbol: KSDeclaration) =
        error("the enum's wire values must be unique", symbol)

    fun enumValueOutOfRange(symbol: KSNode) =
        error(
            "the enum's integer value is outside the safe-integer range -9007199254740991..9007199254740991 (method-definitions.md section 6)",
            symbol,
        )

    companion object {
        /** A Kotlin type as written, for a diagnostic message. */
        fun renderType(type: KSType): String {
            val declaration = type.declaration
            val name = declaration.qualifiedName?.asString() ?: declaration.simpleName.asString()
            val arguments = type.arguments
            return if (arguments.isEmpty()) {
                name + if (type.isMarkedNullable) "?" else ""
            } else {
                val rendered = arguments.joinToString(", ") { it.type?.resolve()?.let { argument -> renderType(argument) } ?: "?" }
                "$name<$rendered>" + if (type.isMarkedNullable) "?" else ""
            }
        }
    }
}

/** Analyzes one declared module into its [ModuleModel]. */
internal class ModuleAnalyzer(private val diagnostics: Diagnostics) {
    /**
     * The model of the module [declaration] declares as [moduleName], or null
     * when a diagnostic was reported (the module then generates no code).
     */
    fun analyze(declaration: KSClassDeclaration, moduleName: String): ModuleModel? {
        if (declaration.classKind != ClassKind.OBJECT) {
            diagnostics.moduleNotObject(declaration)
            return null
        }
        if (!isNameable(declaration)) {
            diagnostics.moduleNotNameable(declaration)
            return null
        }
        val moduleType = declaration.qualifiedName?.asString()
        if (moduleType == null) {
            diagnostics.moduleNotNameable(declaration)
            return null
        }
        val resolver = TypeResolver(diagnostics)
        val methods = mutableListOf<MethodModel>()
        val events = mutableListOf<EventModel>()
        val methodNames = mutableSetOf<String>()
        val eventNames = mutableSetOf<String>()
        for (member in declaration.declarations.toList()) {
            if (member !is KSFunctionDeclaration) continue
            val methodAnnotation = member.findAnnotation(AnnotationNames.METHOD)
            val eventAnnotation = member.findAnnotation(AnnotationNames.EVENT)
            if (methodAnnotation == null && eventAnnotation == null) continue
            if (methodAnnotation != null && eventAnnotation != null) {
                diagnostics.bothMethodAndEvent(member)
                return null
            }
            val isEvent = eventAnnotation != null
            val annotation = if (isEvent) eventAnnotation!! else methodAnnotation!!
            val memberName = memberNameOf(annotation, member, moduleName) ?: return null
            if (isEvent) {
                if (!eventNames.add(memberName)) {
                    diagnostics.duplicateMember(memberName, member, event = true)
                    return null
                }
                val event = analyzeEvent(member, memberName, resolver) ?: return null
                events.add(event)
            } else {
                if (!methodNames.add(memberName)) {
                    diagnostics.duplicateMember(memberName, member, event = false)
                    return null
                }
                val method = analyzeMethod(member, memberName, resolver) ?: return null
                methods.add(method)
            }
        }
        return ModuleModel(
            moduleName = moduleName,
            packageName = declaration.packageName.asString(),
            moduleType = moduleType,
            generatedName = declaration.simpleName.asString() + "Slimbridge",
            visibility = if (Modifier.INTERNAL in declaration.modifiers) "internal" else "public",
            methods = methods,
            events = events,
            types = resolver.defs(),
        )
    }

    /** The member name: the annotation's `name` argument, or the function's own name. */
    private fun memberNameOf(
        annotation: KSAnnotation,
        function: KSFunctionDeclaration,
        moduleName: String,
    ): String? {
        val arguments = annotation.arguments
        val argument = arguments.firstOrNull { it.name?.asString() == "name" }
            ?: arguments.singleOrNull { it.name == null }
        val memberName: String
        if (argument == null) {
            memberName = function.simpleName.asString() // the default "" or omitted
        } else {
            val value = argument.value as? String
            if (value == null) {
                diagnostics.nonConstantAnnotationArgument(function)
                return null
            }
            memberName = value.ifEmpty { function.simpleName.asString() }
        }
        if (!NameRules.isSegment(memberName)) {
            diagnostics.invalidMemberName(memberName, function)
            return null
        }
        val fullName = NameRules.fullName(moduleName, memberName)
        if (fullName.length > NameRules.MAX_NAME_LENGTH) {
            diagnostics.fullNameTooLong(fullName, function)
            return null
        }
        return memberName
    }

    private fun analyzeMethod(
        function: KSFunctionDeclaration,
        memberName: String,
        resolver: TypeResolver,
    ): MethodModel? {
        if (Modifier.PRIVATE in function.modifiers || Modifier.PROTECTED in function.modifiers) {
            // The generated object is a different file: it cannot call a
            // private or protected member. An event function is never called
            // by the generated code, so only methods carry this check.
            diagnostics.functionNotCallable(function)
            return null
        }
        if (function.extensionReceiver != null) {
            // The generated handler calls the function on the module object
            // alone: a member extension also needs its receiver, which the
            // handler has no way to supply. An event function is never called
            // by the generated code, so only methods carry this check.
            diagnostics.functionHasExtensionReceiver(function)
            return null
        }
        if (function.typeParameters.isNotEmpty()) {
            // The generated call carries no type arguments, so the compiler
            // cannot infer them and reports the error in the generated
            // source; the diagnostic identifies the annotated declaration
            // instead. An event function is never called by the generated
            // code, so only methods carry this check.
            diagnostics.functionHasTypeParameters(function)
            return null
        }
        val parameters = function.parameters
        if (parameters.size > 1) {
            diagnostics.tooManyParameters(function)
            return null
        }
        val params = parameters.singleOrNull()?.let { parameter ->
            if (parameter.isVararg) {
                // KSP resolves a vararg parameter to its element type, so the
                // record-or-map check below passes; the generated call then
                // passes a single value, and Kotlin resolves it to an
                // unannotated non-vararg overload when the object declares
                // one — the annotated method is silently never invoked. An
                // event function is never called by the generated code, so
                // only methods carry this check.
                diagnostics.functionHasVarargParameter(function)
                return null
            }
            val expr = resolver.resolve(parameter.type.resolve(), TypePosition.PARAMS) ?: return null
            val isRecord = expr is TypeExpr.Ref && resolver.defs()[expr.name] is DefModel.Record
            if (!isRecord && expr !is TypeExpr.MapType) {
                diagnostics.paramsNotRecordOrMap(function)
                return null
            }
            expr
        }
        val result = resolver.resolve(function.returnType?.resolve(), TypePosition.RESULT) ?: return null
        return MethodModel(memberName, function.simpleName.asString(), params, result)
    }

    private fun analyzeEvent(
        function: KSFunctionDeclaration,
        memberName: String,
        resolver: TypeResolver,
    ): EventModel? {
        val returnType = function.returnType?.resolve()
        val returnsUnit = returnType != null &&
            !returnType.isMarkedNullable &&
            returnType.declaration.qualifiedName?.asString() == "kotlin.Unit"
        if (!returnsUnit) {
            diagnostics.eventReturnsValue(function)
            return null
        }
        val parameters = function.parameters
        if (parameters.size > 1) {
            diagnostics.tooManyParameters(function)
            return null
        }
        val parameter = parameters.singleOrNull() ?: return EventModel(memberName, null, null)
        val type = parameter.type.resolve()
        val payload = resolver.resolve(type, TypePosition.PAYLOAD) ?: return null
        return EventModel(memberName, payload, renderKotlinType(type), payloadVisibility(type))
    }

    /**
     * The payload type's effective visibility: "internal" when the payload
     * type or any of its type arguments is internal, directly or through an
     * enclosing declaration (a public type inside an internal container is
     * internal too). The generated `emit` helper is a signature of the
     * generated object: a public helper whose parameter names an internal
     * type does not compile (the object's own visibility caps it either
     * way), so the writer takes the narrower of this and the object's.
     */
    private fun payloadVisibility(type: KSType): String {
        if (effectiveVisibility(type.declaration) == "internal") return "internal"
        for (argument in type.arguments) {
            val argumentType = argument.type?.resolve() ?: continue
            if (payloadVisibility(argumentType) == "internal") return "internal"
        }
        return "public"
    }

    /** The narrowest visibility of [declaration] and everything enclosing it. */
    private fun effectiveVisibility(declaration: KSDeclaration): String {
        var current: KSDeclaration? = declaration
        while (current != null) {
            if (Modifier.INTERNAL in current.modifiers) return "internal"
            current = current.parentDeclaration
        }
        return "public"
    }

    /** The annotation of [this] with the fully qualified name [qualified]. */
    private fun KSDeclaration.findAnnotation(qualified: String): KSAnnotation? =
        (this as? KSAnnotated)?.annotations?.firstOrNull { it.isAnnotation(qualified) }
}

/**
 * Whether [declaration] and everything enclosing it are nameable from the
 * generated file: none of them is private, protected, or local. The module
 * object and its named types (records, enums, event payloads) are all named
 * by the generated code from a different file, so one rule covers both.
 */
internal fun isNameable(declaration: KSDeclaration): Boolean {
    var current: KSDeclaration? = declaration
    while (current != null) {
        val modifiers = current.modifiers
        if (Modifier.PRIVATE in modifiers || Modifier.PROTECTED in modifiers) return false
        if (current.parentDeclaration is KSFunctionDeclaration) return false // a local declaration
        current = current.parentDeclaration
    }
    return true
}