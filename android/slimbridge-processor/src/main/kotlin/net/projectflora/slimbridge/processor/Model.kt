//
// The processor's intermediate model: what a declared module looks like once
// its symbols have been read, in the terms of the method definition format
// (spec/method-definitions.md). The model is plain data, so the definition
// writer and the code writer are pure functions of it and can be unit-tested
// without a Kotlin compilation; reading the symbols that build it is the KSP
// processor's job (SlimBridgeProcessor).
//
// Type references in the generated code are fully qualified, so the model
// carries the qualified name of every named type and of the module object.
//

package net.projectflora.slimbridge.processor

/**
 * One declared module: its name, its methods, its events, and its named types.
 *
 * @property moduleName the module name (the first name segment).
 * @property packageName the package the generated file is written to, the
 *   module object's package.
 * @property moduleType the module object's fully qualified name.
 * @property generatedName the generated registration object's name
 *   (`{TypeName}Slimbridge`).
 */
internal data class ModuleModel(
    val moduleName: String,
    val packageName: String,
    val moduleType: String,
    val generatedName: String,
    /** The module type's visibility: the generated object mirrors it. */
    val visibility: String = "public",
    val methods: List<MethodModel>,
    val events: List<EventModel>,
    /** The named types (records and enums), keyed by their simple name. */
    val types: Map<String, DefModel>,
)

/**
 * One `@SlimBridgeMethod` function. [params] is null when the method takes
 * none. [member] is the wire name and [declarationName] the Kotlin function's
 * own name: they differ when the annotation renames the method, and the
 * generated handler calls the function by its declaration name (the wire name
 * may not exist in Kotlin, and overload resolution targets the annotated
 * signature's parameter types).
 */
internal data class MethodModel(
    val member: String,
    val declarationName: String,
    val params: TypeExpr?,
    val result: TypeExpr,
) {
    /** True when the function returns Unit: the handler answers with null. */
    val returnsUnit: Boolean get() = result == TypeExpr.Null
}

/**
 * One `@SlimBridgeEvent` function. [payload] is null when the event carries
 * none; [payloadKotlinType] is the payload parameter's Kotlin type as written
 * (the generated `emit` helper's parameter), which the [payload] expression
 * alone cannot recover (Int versus Long, and the spelled-out type arguments);
 * [payloadVisibility] is the payload type's effective visibility: "internal"
 * when the payload type or any of its type arguments is internal, directly or
 * through an enclosing declaration.
 */
internal data class EventModel(
    val member: String,
    val payload: TypeExpr?,
    val payloadKotlinType: String?,
    val payloadVisibility: String = "public",
)

/**
 * A type expression (spec/method-definitions.md section 6): the closed subset
 * of JSON Schema the format allows. Named types (records and enums) appear as
 * [Ref]; their definitions live in [ModuleModel.types].
 */
internal sealed interface TypeExpr {
    data object Null : TypeExpr
    data object Boolean : TypeExpr

    /**
     * The format's single integer type expression. [long] is the declared
     * Kotlin type's width: true for a `Long` member, false for an `Int`. The
     * wire format does not distinguish them, but the generated decoders must
     * (`Int` checks the binary64 value against the Int range and narrows,
     * `Long` against the full Long range; a generic cast decoder would erase
     * to one and accept the wrong width).
     * The type is `kotlin.Boolean`: the [Boolean] object below shadows the
     * built-in name inside this interface (as [Ref.name]'s comment records).
     */
    data class Integer(val long: kotlin.Boolean) : TypeExpr

    data object Number : TypeExpr
    data object String : TypeExpr
    data class ArrayType(val items: TypeExpr) : TypeExpr
    data class MapType(val values: TypeExpr) : TypeExpr

    // name is kotlin.String: the String object above shadows the built-in name
    // inside this interface, so a bare String here would mean TypeExpr.String.
    data class Ref(val name: kotlin.String) : TypeExpr
    data class Nullable(val inner: TypeExpr) : TypeExpr
}

/**
 * A record member: [required] is false when the property has a default value.
 * [kotlinType] is the property's Kotlin type as written (the writer needs it
 * to tell Int from Long, and to type the generated decoder's local).
 */
internal data class PropModel(
    val name: String,
    val type: TypeExpr,
    val required: Boolean,
    val kotlinType: String,
)

/** One enum entry: its Kotlin [entryName] and its wire [value]. */
internal data class WireValue<T>(val entryName: String, val value: T)

/** A named type in `$defs`: a record (data class) or an enum. */
internal sealed interface DefModel {
    /** The type's fully qualified Kotlin name, for the generated code. */
    val qualifiedName: String

    data class Record(
        override val qualifiedName: String,
        val props: List<PropModel>,
    ) : DefModel

    data class StringEnum(
        override val qualifiedName: String,
        val entries: List<WireValue<String>>,
    ) : DefModel

    data class IntEnum(
        override val qualifiedName: String,
        val entries: List<WireValue<Long>>,
    ) : DefModel
}