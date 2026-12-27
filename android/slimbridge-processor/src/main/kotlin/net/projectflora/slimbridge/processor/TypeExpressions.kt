//
// Maps a Kotlin declaration type to the method definition format's type
// expression (spec/method-definitions.md section 6), collecting the named
// types (records and enums) a declaration references into the module's
// `$defs` (transitive closure). A reference cycle is followed with a
// reservation of each `$defs` name against the declaration collecting it: in
// this format every cycle passes through a record, a map, or an array, so a
// cycle through named types is fine and terminates here; a cycle of pure
// aliases or nullable wrappers (which section 6 rejects) cannot be produced,
// because every `$defs` entry this processor writes is a record or an enum,
// and both break a cycle.
//
// The resolver reports its problems through the analyzer's diagnostics and
// returns null for a type it cannot describe; the caller decides what that
// means for the declaration being analyzed.
//

package net.projectflora.slimbridge.processor

import com.google.devtools.ksp.getAllSuperTypes
import com.google.devtools.ksp.getConstructors
import com.google.devtools.ksp.symbol.KSAnnotated
import com.google.devtools.ksp.symbol.KSAnnotation
import com.google.devtools.ksp.symbol.KSClassDeclaration
import com.google.devtools.ksp.symbol.KSDeclaration
import com.google.devtools.ksp.symbol.KSPropertyDeclaration
import com.google.devtools.ksp.symbol.KSType
import com.google.devtools.ksp.symbol.ClassKind
import com.google.devtools.ksp.symbol.Modifier

/** Where a type expression is used: the position decides what is allowed. */
internal enum class TypePosition {
    /** A method's `params`: a record or a map, never nullable (protocol section 4). */
    PARAMS,

    /** A method's result: anything, including `Unit` as `{"type": "null"}`. */
    RESULT,

    /** An event's `data`: anything. */
    PAYLOAD,

    /** A record member. */
    MEMBER,
}

/**
 * The type resolver of one module analysis. [defs] collects the `$defs`
 * entries of the module being analyzed, keyed by their simple name.
 */
internal class TypeResolver(private val diagnostics: Diagnostics) {
    /** The `$defs` entries collected so far, keyed by simple name. */
    private val defs = LinkedHashMap<String, DefModel>()

    /**
     * The named types being collected, keyed by their `$defs` name: a
     * reservation against the declaration whose members are being walked. A
     * cycle through a record under collection terminates on the reservation,
     * and a different declaration claiming the same simple name while the
     * reservation stands is the collision the resolver reports (the review's
     * case: a record whose member is another record with the same simple
     * name — entering `$defs` only after the walk would let the inner entry
     * be overwritten by the outer one, and the generated code would call the
     * wrong codec).
     */
    private val reserving = LinkedHashMap<String, KSDeclaration>()

    /** The `$defs` of the analyzed module, sorted by name for the writer. */
    fun defs(): Map<String, DefModel> = defs.toSortedMap()

    /**
     * The type expression of [type] in [position], or null when the type is
     * not describable (a diagnostic is reported then). `Unit` is allowed only
     * as the outermost method result: nested in a list or a map it has no
     * wire shape, and the generated code could not encode it.
     */
    fun resolve(type: KSType?, position: TypePosition): TypeExpr? =
        resolveNested(type, position, rootResult = position == TypePosition.RESULT)

    /**
     * [resolve] with the outermost-result flag: [rootResult] is true only for
     * the type a method returns directly, and false for everything nested in
     * it (list items, map values, and the types those wrap).
     */
    private fun resolveNested(type: KSType?, position: TypePosition, rootResult: Boolean): TypeExpr? {
        if (type == null) {
            // A type that does not resolve is a compile error anyway; report
            // it here so the module never fails silently.
            diagnostics.unsupportedType(null, null)
            return null
        }
        if (type.isMarkedNullable) {
            // A nullable wraps any describable type; the wrapper itself is
            // never nullable (the format's anyOf has exactly one null branch).
            val inner = resolveNested(type.makeNotNullable(), position, rootResult) ?: return null
            if (inner == TypeExpr.Null) {
                // A nullable Unit (as a result or anywhere else) has no shape.
                diagnostics.unsupportedType(type, null)
                return null
            }
            return TypeExpr.Nullable(inner)
        }
        return resolveNonNull(type, position, rootResult)
    }

    private fun resolveNonNull(type: KSType, position: TypePosition, rootResult: Boolean): TypeExpr? {
        val declaration = type.declaration
        return when (declaration.qualifiedName?.asString()) {
            "kotlin.Int" -> TypeExpr.Integer(long = false)
            "kotlin.Long" -> TypeExpr.Integer(long = true)
            "kotlin.Double" -> TypeExpr.Number
            "kotlin.String" -> TypeExpr.String
            "kotlin.Boolean" -> TypeExpr.Boolean
            "kotlin.Unit" -> when {
                rootResult -> TypeExpr.Null
                position == TypePosition.RESULT -> {
                    diagnostics.unsupportedType(type, "Unit is only the method's own result, never an item of one")
                    null
                }
                else -> {
                    diagnostics.unsupportedType(type, "Unit is only a method result")
                    null
                }
            }
            "kotlin.collections.List" -> {
                val argument = type.arguments.singleOrNull() ?: return unsupported(type)
                val items = resolveNested(argument.type?.resolve(), position, rootResult = false) ?: return null
                TypeExpr.ArrayType(items)
            }
            "kotlin.collections.Map" -> {
                val arguments = type.arguments
                val key = arguments.getOrNull(0)?.type?.resolve()
                val value = arguments.getOrNull(1)?.type?.resolve()
                if (arguments.size != 2 || key?.declaration?.qualifiedName?.asString() != "kotlin.String") {
                    return unsupported(type)
                }
                if (key.isMarkedNullable) {
                    // The key type's declaration is kotlin.String either way;
                    // the nullability lives on the type. A nullable key would
                    // generate put(key, ...) into a buildMap<String, JsonValue>,
                    // which cannot compile.
                    diagnostics.unsupportedType(type, "a map key must not be nullable")
                    return null
                }
                val values = resolveNested(value, position, rootResult = false) ?: return null
                TypeExpr.MapType(values)
            }
            else -> {
                val classDeclaration = declaration as? KSClassDeclaration ?: return unsupported(type)
                resolveNamed(classDeclaration, type, position)
            }
        }
    }

    /** A named type: a data class (record) or an enum class, collected into `$defs`. */
    private fun resolveNamed(
        declaration: KSClassDeclaration,
        type: KSType,
        position: TypePosition,
    ): TypeExpr? {
        val kind = declaration.classKind
        val isRecord = kind == ClassKind.CLASS && Modifier.DATA in declaration.modifiers
        val isEnum = kind == ClassKind.ENUM_CLASS
        if (!isRecord && !isEnum) return unsupported(type)
        if (declaration.typeParameters.isNotEmpty()) return unsupported(type)
        if (!isNameable(declaration)) {
            // The generated decoder, encoder, and emit helper name this type
            // from their own file: a private, protected, or local type does
            // not compile there, at any visibility the writer picks for them
            // (an event payload is the case that reaches here without the
            // generated code calling the event).
            diagnostics.namedTypeNotNameable(declaration)
            return null
        }
        val simpleName = declaration.simpleName.asString()
        if (!isDefName(simpleName)) {
            diagnostics.defName(declaration)
            return null
        }
        val existing = defs[simpleName]
        if (existing != null) {
            // The same type reached again is fine; a different type with the
            // same simple name cannot share one `$defs` key. Generation stops
            // here, like the reservation branch below: the completed
            // definition stays, and returning a reference to it for the other
            // type would write the output files of a module the diagnostic
            // rejected.
            if (existing.qualifiedName != declaration.qualifiedName?.asString()) {
                diagnostics.conflictingDefName(declaration)
                return null
            }
            return TypeExpr.Ref(simpleName)
        }
        val reserved = reserving[simpleName]
        if (reserved != null) {
            // The name is claimed by a declaration still being collected:
            // reaching it again is a cycle through this record, and a
            // different declaration claiming it stops generation here — the
            // definition file cannot hold both, and generating the inner
            // reference against the outer codec would not compile.
            if (reserved.qualifiedName?.asString() != declaration.qualifiedName?.asString()) {
                diagnostics.conflictingDefName(declaration)
                return null
            }
            return TypeExpr.Ref(simpleName)
        }
        reserving[simpleName] = declaration
        val def = if (isRecord) recordDef(declaration, simpleName) else enumDef(declaration, simpleName)
        reserving.remove(simpleName)
        if (def == null) return null
        defs[simpleName] = def
        return TypeExpr.Ref(simpleName)
    }

    /** A data class as a record: its constructor property parameters are the members. */
    private fun recordDef(declaration: KSClassDeclaration, simpleName: String): DefModel.Record? {
        val constructor = declaration.primaryConstructor
        if (constructor != null &&
            (Modifier.PRIVATE in constructor.modifiers || Modifier.PROTECTED in constructor.modifiers)
        ) {
            // The generated decoder constructs the record from its own file:
            // a private or protected constructor does not compile there, no
            // matter which properties the record exposes.
            diagnostics.recordConstructorNotCallable(declaration)
            return null
        }
        val parameters = constructor?.parameters ?: emptyList()
        val properties = declaration.declarations.filterIsInstance<KSPropertyDeclaration>().toList()
        // A constructor parameter that becomes a property (val or var) has a
        // property declaration of its name among the class declarations; a
        // plain parameter does not, and a body property matches no parameter
        // name (Kotlin rejects both overlaps).
        val parameterNames = parameters.map { it.name?.asString() }.toSet()
        val propertyNames = properties.map { it.simpleName.asString() }.toSet()
        val bodyProperties = properties.filter { it.simpleName.asString() !in parameterNames }
        if (bodyProperties.isNotEmpty()) {
            diagnostics.recordBodyProperty(declaration, bodyProperties.first().simpleName.asString())
            return null
        }
        val props = ArrayList<PropModel>()
        // The declared member types, by name: the secondary-constructor check
        // below compares the constructor's parameter types against them.
        val memberKstTypes = HashMap<String, KSType>()
        for (parameter in parameters) {
            val name = parameter.name?.asString() ?: continue
            if (name !in propertyNames) {
                // A constructor parameter that is not a property is not part
                // of the record, and the generated decoder could not fill it.
                diagnostics.unsupportedType(
                    parameter.type.resolve(),
                    "constructor parameter $name is not a property",
                )
                return null
            }
            if (!NameRules.isSegment(name)) {
                diagnostics.recordMemberName(name, declaration)
                return null
            }
            val property = properties.firstOrNull { it.simpleName.asString() == name }
            if (property != null &&
                (Modifier.PRIVATE in property.modifiers || Modifier.PROTECTED in property.modifiers)
            ) {
                // The generated encoder reads every member from its own file:
                // a private or protected property does not compile there (a
                // protected property is readable only from subclasses).
                diagnostics.recordMemberNotAccessible(name, property)
                return null
            }
            val parameterKstType = parameter.type.resolve()
            val memberType = resolve(parameterKstType, TypePosition.MEMBER) ?: return null
            props.add(
                PropModel(
                    name,
                    memberType,
                    required = !parameter.hasDefault,
                    kotlinType = renderKotlinType(parameterKstType),
                ),
            )
            memberKstTypes[name] = parameterKstType
        }
        // The generated decoder calls the primary constructor by named
        // arguments: the members it leaves out take the primary constructor's
        // own defaults (method-definitions.md section 7). A secondary
        // constructor that applies to one of those calls can be selected for
        // it instead, and then the omitted members carry the secondary
        // constructor's own values instead of the primary's defaults. The
        // emitted calls are the required members plus every subset of the
        // optional ones, so a secondary constructor applies to one of them
        // exactly when both of these hold:
        //
        // - Every required member, which every call supplies, has a parameter
        //   of its name that can take the generated argument (the argument
        //   carries the member's declared type).
        // - Every parameter the constructor needs an argument for (no default,
        //   not a vararg) is a member that can supply it.
        //
        // The call supplying just those members is then one it takes. Any
        // other parameter only has to be omittable: an optional member whose
        // type does not fit its parameter rules out the calls that supply it,
        // not the ones that leave it out. Which constructor the compiler
        // selects for an applicable call is the compiler's to decide, so such
        // a record is rejected rather than generated against. A private or
        // protected secondary constructor is not callable from the generated
        // file and cannot take a call over.
        val requiredNames = props.filter { it.required }.map { it.name }
        for (secondary in declaration.getConstructors()) {
            if (secondary == constructor) continue
            if (Modifier.PRIVATE in secondary.modifiers || Modifier.PROTECTED in secondary.modifiers) continue
            // The parameters some member's argument can be passed to.
            val suppliable = secondary.parameters.filter { param ->
                val memberType = memberKstTypes[param.name?.asString()]
                memberType != null && acceptsGeneratedArgument(param.type.resolve(), memberType)
            }.mapNotNull { it.name?.asString() }.toSet()
            val takesRequiredMembers = suppliable.containsAll(requiredNames)
            val needsNothingElse = secondary.parameters.all {
                it.hasDefault || it.isVararg || it.name?.asString() in suppliable
            }
            if (takesRequiredMembers && needsNothingElse) {
                diagnostics.recordSecondaryConstructor(secondary)
                return null
            }
        }
        val optionalCount = props.count { !it.required }
        if (optionalCount > MAX_OPTIONAL_MEMBERS) {
            diagnostics.tooManyOptionalMembers(declaration, optionalCount)
            return null
        }
        // The decoder answers every subset of the optional members: each of
        // the 2^optionalCount constructor branches repeats every required
        // argument, so the required members multiply the branch count into
        // the method's size. Bound the constructor arguments the decoder
        // emits in total — required x branches, plus each optional member's
        // appearance in half the branches — so the generated method stays
        // within the JVM's per-method limit (the review's case: 100 required
        // and 8 optional members compiled to a decodeArgs method too large
        // for the JVM).
        val requiredCount = props.count { it.required }
        val optionalEmissions =
            if (optionalCount > 0) optionalCount.toLong() * (1L shl (optionalCount - 1)) else 0L
        val decoderArgs = requiredCount.toLong() * (1L shl optionalCount) + optionalEmissions
        if (decoderArgs > MAX_DECODER_ARGS) {
            diagnostics.recordDecoderTooLarge(declaration, requiredCount, optionalCount, decoderArgs)
            return null
        }
        return DefModel.Record(declaration.qualifiedName?.asString() ?: simpleName, props)
    }

    /**
     * Whether the generated argument for a member — static type
     * [memberType], the member's declared type; a present optional member
     * arrives as its own type, non-null after `!!` — can flow into a
     * secondary-constructor parameter of type [paramType], i.e. whether the
     * constructor is applicable to the call the decoder emits for that
     * member. Decided only where the types leave no doubt; everything else
     * counts as applicable, so an undecided constructor keeps the rejection.
     */
    private fun acceptsGeneratedArgument(paramType: KSType, memberType: KSType): Boolean {
        // A nullable member type never flows into a non-null parameter: the
        // decoder's argument keeps the member's declared nullability (a
        // present non-nullable optional arrives as `!!`, so only a nullable
        // member produces a nullable argument).
        if (memberType.isMarkedNullable && !paramType.isMarkedNullable) return false
        // An error type decides nothing: it counts as applicable.
        if (paramType.isError || memberType.isError) return true
        val paramDecl = paramType.declaration as? KSClassDeclaration ?: return true
        val memberDecl = memberType.declaration as? KSClassDeclaration ?: return true
        // Generics and type arguments would need a full subtype check: they
        // count as applicable.
        if (paramDecl.typeParameters.isNotEmpty() || memberDecl.typeParameters.isNotEmpty()) return true
        if (paramType.arguments.isNotEmpty() || memberType.arguments.isNotEmpty()) return true
        // A class is its own type. Compared by qualified name: two resolve()
        // calls may hand back distinct symbol instances for one class.
        val paramQName = paramDecl.qualifiedName?.asString()
        if (paramQName == memberDecl.qualifiedName?.asString()) return true
        // Any takes every argument (getAllSuperTypes does not report the
        // implicit Any supertype).
        if (paramQName == "kotlin.Any") return true
        // Otherwise the argument flows exactly when the member type is a
        // declared subtype of the parameter type.
        return memberDecl.getAllSuperTypes().any { it.declaration.qualifiedName?.asString() == paramQName }
    }

    /**
     * An enum class: its entries' wire values come from the per-entry
     * annotations (KSP2 cannot read entry constructor arguments), so every
     * entry is `@SlimBridgeEnumValue` (string), `@SlimBridgeEnumIntValue`
     * (integer), or neither (a string entry named by its own name).
     */
    private fun enumDef(declaration: KSClassDeclaration, simpleName: String): DefModel? {
        val entries = declaration.declarations
            .filterIsInstance<KSClassDeclaration>()
            .filter { it.classKind == ClassKind.ENUM_ENTRY }
            .toList()
        if (entries.isEmpty()) {
            diagnostics.emptyEnum(declaration)
            return null
        }
        val strings = ArrayList<WireValue<String>>()
        val integers = ArrayList<WireValue<Long>>()
        var hasInt = false
        var hasStringValue = false
        var hasPlain = false
        for (entry in entries) {
            val entryName = entry.simpleName.asString()
            val stringAnnotation = entry.findAnnotation(AnnotationNames.ENUM_VALUE)
            val intAnnotation = entry.findAnnotation(AnnotationNames.ENUM_INT_VALUE)
            if (stringAnnotation != null && intAnnotation != null) {
                diagnostics.enumKindMixed(entry)
                return null
            }
            if (intAnnotation != null) {
                val value = intAnnotation.constantArgument("value") as? Long
                if (value == null) {
                    diagnostics.enumValueMissing(entry)
                    return null
                }
                if (value < MIN_SAFE_INTEGER || value > MAX_SAFE_INTEGER) {
                    diagnostics.enumValueOutOfRange(entry)
                    return null
                }
                hasInt = true
                integers.add(WireValue(entryName, value))
            } else if (stringAnnotation != null) {
                val value = stringAnnotation.constantArgument("value") as? String
                if (value == null) {
                    diagnostics.enumValueMissing(entry)
                    return null
                }
                hasStringValue = true
                strings.add(WireValue(entryName, value))
            } else {
                hasPlain = true
                strings.add(WireValue(entryName, entryName)) // a string entry named by its own name
            }
        }
        if (hasInt) {
            if (hasStringValue) {
                diagnostics.enumKindMixed(declaration)
                return null
            }
            if (hasPlain) {
                diagnostics.enumIntValueMissing(declaration)
                return null
            }
            val values = integers.map { it.value }
            if (values.toSet().size != values.size) {
                diagnostics.enumValuesDuplicated(declaration)
                return null
            }
            return DefModel.IntEnum(declaration.qualifiedName?.asString() ?: simpleName, integers)
        }
        val values = strings.map { it.value }
        if (values.toSet().size != values.size) {
            diagnostics.enumValuesDuplicated(declaration)
            return null
        }
        return DefModel.StringEnum(declaration.qualifiedName?.asString() ?: simpleName, strings)
    }

    /** The annotation of [this] with the fully qualified name [qualified]. */
    private fun KSDeclaration.findAnnotation(qualified: String): KSAnnotation? =
        (this as? KSAnnotated)?.annotations?.firstOrNull { it.isAnnotation(qualified) }

    /** The compile-time constant argument [name] of this annotation. */
    private fun KSAnnotation.constantArgument(name: String): Any? {
        for (argument in arguments) {
            val argumentName = argument.name?.asString()
            if (argumentName == name || (argumentName == null && arguments.size == 1)) return argument.value
        }
        return null
    }

    private fun unsupported(type: KSType): Nothing? {
        diagnostics.unsupportedType(type, null)
        return null
    }

    companion object {
        /**
         * `$defs` names are PascalCase ASCII (spec section 6): they match
         * `^[A-Z][A-Za-z0-9]*$`. Non-ASCII letters are not digits of the
         * format's alphabet — `Café` would pass a Unicode letter check but is
         * rejected when the file is validated for TypeScript generation.
         */
        fun isDefName(name: String): Boolean =
            name.isNotEmpty() && name[0] in 'A'..'Z' &&
                name.all { it in 'A'..'Z' || it in 'a'..'z' || it in '0'..'9' }

        /**
         * The most optional members one record may declare. The generated
         * decoder answers every subset of the present optional members (one
         * constructor branch each, so the constructor's own defaults apply to
         * the members it leaves out), and the branches of a larger record do
         * not fit into one JVM method.
         */
        const val MAX_OPTIONAL_MEMBERS = 8

        /**
         * The most constructor arguments one record's generated decoder may
         * emit across all of its branches. Every branch answering a subset of
         * the optional members repeats all the required arguments, so the
         * required members multiply the branch count into the method's size;
         * past this bound the JVM's per-method limit rejects the generated
         * decoder with "Method too large". Calibrated empirically at the
         * worst-case optional count (8): 64 required and 8 optional members
         * (17408 arguments) compile, 96 required (25600) do not. 16384 is a
         * power of two below the highest compiling count, so every allowed
         * record's decoder fits one method.
         */
        const val MAX_DECODER_ARGS = 16384

        /** The safe-integer bound of spec section 6 (2^53 - 1). */
        const val MAX_SAFE_INTEGER = 9007199254740991L
        const val MIN_SAFE_INTEGER = -9007199254740991L
    }
}

/** The annotation names the processor reads, fully qualified. */
internal object AnnotationNames {
    const val MODULE = "net.projectflora.slimbridge.SlimBridgeModule"
    const val METHOD = "net.projectflora.slimbridge.SlimBridgeMethod"
    const val EVENT = "net.projectflora.slimbridge.SlimBridgeEvent"
    const val ENUM_VALUE = "net.projectflora.slimbridge.SlimBridgeEnumValue"
    const val ENUM_INT_VALUE = "net.projectflora.slimbridge.SlimBridgeEnumIntValue"
}

/**
 * Whether [this] is the annotation named [qualified]. The annotation type is
 * resolved for the qualified name; when it does not resolve, the short name
 * is the only signal left.
 */
internal fun KSAnnotation.isAnnotation(qualified: String): Boolean {
    val resolved = annotationType.resolve()?.declaration?.qualifiedName?.asString()
    if (resolved != null) return resolved == qualified
    return shortName.asString() == qualified.substringAfterLast('.')
}

/**
 * The Kotlin type as written, for the generated code's explicit type
 * references: the type expression alone cannot recover it (Int versus Long,
 * and the spelled-out type arguments). The name segments are quoted where the
 * source escapes them: a type nested in a module object named `Demo Module`
 * carries that segment in its qualified name, and the generated code writes
 * it backtick-quoted.
 */
internal fun renderKotlinType(type: KSType): String {
    val declaration = type.declaration
    val name = declaration.qualifiedName?.asString() ?: declaration.simpleName.asString()
    val arguments = type.arguments
    val base = if (arguments.isEmpty()) {
        quoteSegments(name)
    } else {
        val rendered = arguments.joinToString(", ") {
            it.type?.resolve()?.let(::renderKotlinType) ?: "?"
        }
        "${quoteSegments(name)}<$rendered>"
    }
    return base + if (type.isMarkedNullable) "?" else ""
}
