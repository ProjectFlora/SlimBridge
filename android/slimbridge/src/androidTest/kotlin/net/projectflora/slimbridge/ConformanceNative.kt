//
// The native test API of the conformance suite (conformance/README.md,
// "Native test API"), registered on the Android adapter under test.
//

package net.projectflora.slimbridge

import android.os.Handler
import android.os.Looper
import java.time.Duration
import kotlin.coroutines.resume
import kotlin.coroutines.suspendCoroutine

/**
 * Registers the `conformance` module on the [Bridge] under test, and allows the
 * runner page's origin for it and for delivery.
 *
 * Every method checks its params as conformance/README.md's table says; params
 * that do not follow it are answered with -32602 (Invalid params).
 * `conformance.events` is not registered: the Android adapter has no native
 * event listener, so the harness does not offer the `nativeEvents` capability.
 */
object ConformanceNative {
    /** The module every method of the native test API belongs to. */
    const val MODULE = "conformance"

    /** The default timeout of `conformance.callJs`, in milliseconds. */
    private const val DEFAULT_CALL_TIMEOUT_MS = 5000

    /**
     * Registers the native test API on [bridge], allowing [allowedOrigin] (the
     * runner page's origin) for the `conformance` module, and for the events
     * and calls it sends to the page. Must run on the main thread, like every
     * [Bridge] method.
     */
    fun register(bridge: Bridge, allowedOrigin: String) {
        bridge.setAllowedOrigins(MODULE, AllowedOrigins.Origins(setOf(allowedOrigin)))
        bridge.setDeliveryAllowedOrigins(AllowedOrigins.Origins(setOf(allowedOrigin)))

        // An absent `params` already arrives as `{}` (spec section 4).
        bridge.register("$MODULE.echo") { params -> params }

        bridge.register("$MODULE.fail") { params ->
            val members = objectMembers(params, setOf("code", "message", "data"))
            val code = (members["code"] as? JsonNumber)?.toIntOrNull()
                ?: throw invalidParams("code must be a 32-bit integer")
            val message = (members["message"] as? JsonString)?.value
                ?: throw invalidParams("message must be a string")
            // A null `data` member sends no `data`; JsonNull sends an explicit null.
            throw BridgeError(code, message, members["data"])
        }

        bridge.register("$MODULE.emit") { params ->
            val members = objectMembers(params, setOf("event", "data"))
            val event = (members["event"] as? JsonString)?.value
                ?: throw invalidParams("event must be a valid name")
            if (!ProtocolRules.isValidName(event) || event.startsWith(ProtocolRules.RESERVED_PREFIX)) {
                throw invalidParams("event must be a valid name")
            }
            // The event is queued (or handed to the page) before the handler
            // returns, so it reaches the page before the response (spec section 6).
            bridge.emit(event, members["data"])
            JsonNull
        }

        bridge.register("$MODULE.callJs") { params ->
            val members = objectMembers(params, setOf("method", "params", "timeoutMs"))
            val method = (members["method"] as? JsonString)?.value
                ?: throw invalidParams("method must be a valid name")
            if (!ProtocolRules.isValidName(method) || method.startsWith(ProtocolRules.RESERVED_PREFIX)) {
                throw invalidParams("method must be a valid name")
            }
            val callParams = members["params"]
            if (callParams != null && callParams !is JsonObject) {
                throw invalidParams("params must be an object")
            }
            var timeoutMs = DEFAULT_CALL_TIMEOUT_MS
            val timeoutParam = members["timeoutMs"]
            if (timeoutParam != null) {
                val timeout = (timeoutParam as? JsonNumber)?.toIntOrNull()
                if (timeout == null || timeout <= 0) throw invalidParams("timeoutMs must be a positive integer")
                timeoutMs = timeout
            }
            try {
                val result = bridge.call(method, callParams, Duration.ofMillis(timeoutMs.toLong()))
                JsonObject("result" to result)
            } catch (error: BridgeError) {
                // The call's failure is the result, so that the case sees what
                // the native side received (including a locally produced -32001).
                val errorMembers = mutableListOf<Pair<String, JsonValue>>(
                    "code" to JsonNumber.of(error.code),
                    "message" to JsonString(error.message),
                )
                error.data?.let { errorMembers.add("data" to it) }
                JsonObject("error" to JsonObject(errorMembers.toMap()))
            }
        }

        bridge.register("$MODULE.slowReply") { params ->
            val members = objectMembers(params, setOf("delayMs", "result"))
            val delayMs = (members["delayMs"] as? JsonNumber)?.toIntOrNull()
                ?: throw invalidParams("delayMs must be a non-negative integer")
            if (delayMs < 0) throw invalidParams("delayMs must be a non-negative integer")
            // Sleeping suspends only this handler: other messages are handled
            // meanwhile, as the README requires.
            delayMillis(delayMs.toLong())
            members["result"] ?: JsonNull
        }
    }

    /** The members of `params`, which may only have the `allowed` names. */
    private fun objectMembers(params: JsonObject, allowed: Set<String>): Map<String, JsonValue> {
        val members = LinkedHashMap<String, JsonValue>()
        for ((name, value) in params) {
            if (name !in allowed) throw invalidParams("unknown parameter $name")
            members[name] = value
        }
        return members
    }

    /** Resumes after about [ms] milliseconds, on the main thread, without blocking it. */
    private suspend fun delayMillis(ms: Long) {
        suspendCoroutine<Unit> { continuation ->
            Handler(Looper.getMainLooper()).postDelayed({ continuation.resume(Unit) }, ms)
        }
    }

    private fun invalidParams(detail: String): BridgeError =
        BridgeError(ErrorCode.INVALID_PARAMS, "Invalid params: $detail")
}
