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
// rejecting a value too large for a finite Double, and a method whose wire
// name differs from its declaration name.
//

package net.projectflora.slimbridge

@SlimBridgeModule("parity")
object ParityModule {
    data class Greeting(val message: String, val times: Int = 1)
    data class Numbers(val count: Int, val total: Long)
    data class Reading(val value: Double)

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

    @SlimBridgeEvent("greeted")
    fun greeted(payload: String) {}

    @SlimBridgeEvent("ping")
    fun ping() {}
}