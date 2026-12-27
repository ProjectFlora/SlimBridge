//
// The annotation API for declaring bridge modules with KSP (#55). The
// slimbridge-processor module reads these annotations and generates the
// registration code and the module's method definition file
// (spec/method-definitions.md). An app that declares no module with these
// annotations never builds the processor, and the annotations add nothing to
// the runtime beyond the five (tiny) annotation classes below.
//

package net.projectflora.slimbridge

/**
 * Declares the annotated [object] as a SlimBridge module named [name].
 *
 * [name] is the module name: one lowerCamelCase segment, the first segment of
 * every method and event name the module defines, and never `slimbridge`
 * (spec section 8 of the protocol). The module's methods are its member
 * functions marked with [SlimBridgeMethod], and its events are its member
 * functions marked with [SlimBridgeEvent].
 *
 * The processor generates a registration object for the module, holding a
 * `register(bridge)` function that registers every method on a [Bridge] and an
 * `emit` helper per event (see android/README.md, "Declaring modules with
 * annotations"). Invalid names and types the method definition format cannot
 * describe are compile-time errors reported by the processor.
 *
 * The module must be an `object`: the generated handlers capture no instance,
 * so stateful modules keep their state however they like inside the function
 * bodies (an `object` is itself a singleton). The module and every declaration
 * enclosing it must be visible from the generated file, so a `private` or
 * local module is a compile-time error.
 *
 * ```kotlin
 * @SlimBridgeModule("sensor")
 * object SensorModule {
 *     @SlimBridgeMethod
 *     fun reading(params: Reading): String = ...
 * }
 *
 * SensorModuleSlimbridge.register(bridge)
 * ```
 *
 * @property name the module name, required and never empty.
 */
@Retention(AnnotationRetention.RUNTIME)
@Target(AnnotationTarget.CLASS)
public annotation class SlimBridgeModule(public val name: String)

/**
 * Marks a member function of a [SlimBridgeModule] `object` as a bridge method,
 * registered under the name `module.name`: [name] when it is not empty, and
 * otherwise the function's own name. Both must be valid name segments, and the
 * full `module.member` name at most 128 characters (spec section 8).
 *
 * The function takes no parameters or exactly one, the `params` object the page
 * sends (an empty object when the page sent none), and returns its result,
 * which the processor encodes as the response. A function returning [Unit]
 * answers with `null`. The parameter type must be a record or a map, and the
 * result must be a type the method definition format describes (spec
 * method-definitions.md, sections 4, 6, and 8); anything else is a
 * compile-time error.
 *
 * Throwing a [BridgeError] answers with that error object; any other exception
 * answers -32603 (Internal error), as with a hand-registered handler. The
 * function may be `suspend`; it starts on the main thread, so move blocking
 * work off it.
 *
 * @property name the member name, or empty (the default) to use the function's
 *   name.
 */
@Retention(AnnotationRetention.RUNTIME)
@Target(AnnotationTarget.FUNCTION)
public annotation class SlimBridgeMethod(public val name: String = "")

/**
 * Marks a member function of a [SlimBridgeModule] `object` as an event
 * declaration, named `module.name`: [name] when it is not empty, and otherwise
 * the function's own name (same rules as [SlimBridgeMethod]).
 *
 * The declared function is never called: it declares the event, and the
 * processor generates the `emit` helper that sends it. The function's single
 * parameter, if it has one, is the event's payload type; a function without a
 * parameter declares an event with no payload, and the generated helper omits
 * the `data` member (spec section 6). A function with more than one parameter,
 * or a payload type the format cannot describe, is a compile-time error. The
 * function must return [Unit].
 *
 * @property name the member name, or empty (the default) to use the function's
 *   name.
 */
@Retention(AnnotationRetention.RUNTIME)
@Target(AnnotationTarget.FUNCTION)
public annotation class SlimBridgeEvent(public val name: String = "")

/**
 * Gives an enum entry its string wire value, for an enum used as a method
 * parameter, result, or event payload (a "string enum", spec
 * method-definitions.md section 8). An entry without this annotation takes its
 * own name as its wire value, so a string enum needs no annotation at all when
 * its entry names are the wire values.
 *
 * Every entry of one enum must agree: all string (with or without this
 * annotation) or all integer (with [SlimBridgeEnumIntValue]). Mixing the two,
 * or a value that is not unique within the enum, is a compile-time error.
 *
 * @property value the wire value.
 */
@Retention(AnnotationRetention.RUNTIME)
@Target(AnnotationTarget.FIELD)
public annotation class SlimBridgeEnumValue(public val value: String)

/**
 * Gives an enum entry its integer wire value, for an enum used as a method
 * parameter, result, or event payload (an "integer enum", spec
 * method-definitions.md section 8). Unlike a string enum, an integer enum
 * needs this annotation on every entry: an entry's name is not a number.
 *
 * The value is a JSON integer, declared as a [Long] to cover the whole
 * safe-integer range JavaScript can represent (spec method-definitions.md
 * section 6); a value outside that range, or one not unique within the enum,
 * is a compile-time error.
 *
 * @property value the wire value.
 */
@Retention(AnnotationRetention.RUNTIME)
@Target(AnnotationTarget.FIELD)
public annotation class SlimBridgeEnumIntValue(public val value: Long)