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
// code/message/data, and events with and without a payload.
//

package net.projectflora.slimbridge

@SlimBridgeModule("parity")
object ParityModule {
    data class Greeting(val message: String, val times: Int = 1)

    @SlimBridgeMethod
    fun greet(params: Greeting): String = params.message.repeat(params.times)

    @SlimBridgeMethod
    fun voidMethod() {}

    @SlimBridgeMethod("noArgs")
    fun noArgs(): Int = 42

    @SlimBridgeMethod
    fun failing(params: Greeting): String =
        throw BridgeError(42, "App failure", JsonObject("detail" to JsonString("x")))

    @SlimBridgeEvent("greeted")
    fun greeted(payload: String) {}

    @SlimBridgeEvent("ping")
    fun ping() {}
}