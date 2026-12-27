//
// The fixture module of the parity tests (#55): declared with the
// annotations and compiled by the real build's KSP (`kspDebugUnitTestKotlin`
// runs the processor over the unit-test sources). The generated registration
// object is registered on `BridgeCore` beside the hand-written equivalent,
// and the shared request table answers identically on both.
//
// The methods and events cover the wire-level acceptance criteria: a
// successful call, a missing and a wrong-typed member (-32602 carrying the
// member path), a void method answering null, a no-param method ignoring
// params, a handler `BridgeError` reaching the page with its
// code/message/data, and events with and without a payload. They also pin
// the decoding contract the review asked for: an Int member rejecting a
// value over its range while a Long member keeps it, a Double member
// rejecting a value too large for a finite Double, a method whose wire
// name differs from its declaration name, and — through the integer enum
// and the Int and Long members — the binary64 contract of
// method-definitions.md section 6: the rounding input 1.00000000000000001
// denotes the integer 1, and a fraction no rounding clears is -32602.
//

package net.projectflora.slimbridge

@SlimBridgeModule("parity")
object ParityModule {
    data class Greeting(val message: String, val times: Int = 1)
    data class Numbers(val count: Int, val total: Long)
    data class Reading(val value: Double)
    enum class Quality {
        @SlimBridgeEnumIntValue(1) LOW,
        @SlimBridgeEnumIntValue(2) HIGH,
    }

    data class Rating(val level: Quality)

    @SlimBridgeMethod
    fun greet(params: Greeting): String = params.message.repeat(params.times)

    @SlimBridgeMethod
    fun voidMethod() {}

    @SlimBridgeMethod("noArgs")
    fun noArgs(): Int = 42

    @SlimBridgeMethod
    fun failing(params: Greeting): String =
        throw BridgeError(42, "App failure", JsonObject("detail" to JsonString("x")))

    // The wire name ("sum") differs from the declaration name: the generated
    // handler calls add and registers it as parity.sum.
    @SlimBridgeMethod("sum")
    fun add(params: Numbers): String = "${params.count}/${params.total}"

    @SlimBridgeMethod
    fun echo(params: Reading): Double = params.value

    @SlimBridgeMethod
    fun rate(params: Rating): String = params.level.name

    @SlimBridgeEvent("greeted")
    fun greeted(payload: String) {}

    @SlimBridgeEvent("ping")
    fun ping() {}
}

// The app package's shadow of kotlin.RuntimeException (the Orca Bot scenario,
// review 6523473970): the generated registration object is written to this
// package, so a catch of the unqualified name would bind to this class, not
// to kotlin.RuntimeException. It extends kotlin.RuntimeException, so the
// generated wrapper compiles either way; the rollback tests prove the
// generated catch still catches the conflict's BridgeRegistrationException.
class RuntimeException : kotlin.RuntimeException("the app package's RuntimeException")