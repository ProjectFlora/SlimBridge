//
// Minimal stubs of the slimbridge library API the generated code references
// (#55, plan approach 8): the Android library is an AAR, which a JVM test
// classpath cannot read, so the processor tests compile the generated code
// against these stubs. The signatures mirror net.projectflora.slimbridge;
// the bodies are never called (the generated code is compiled, not run — the
// parity tests in the slimbridge module run it for real).
//

package net.projectflora.slimbridge

// The annotation API (Annotations.kt).

@Retention(AnnotationRetention.RUNTIME)
@Target(AnnotationTarget.CLASS)
annotation class SlimBridgeModule(val name: String)

@Retention(AnnotationRetention.RUNTIME)
@Target(AnnotationTarget.FUNCTION)
annotation class SlimBridgeMethod(val name: String = "")

@Retention(AnnotationRetention.RUNTIME)
@Target(AnnotationTarget.FUNCTION)
annotation class SlimBridgeEvent(val name: String = "")

@Retention(AnnotationRetention.RUNTIME)
@Target(AnnotationTarget.FIELD)
annotation class SlimBridgeEnumValue(val value: String)

@Retention(AnnotationRetention.RUNTIME)
@Target(AnnotationTarget.FIELD)
annotation class SlimBridgeEnumIntValue(val value: Long)

// The JSON API (JsonValue.kt).

sealed class JsonValue

object JsonNull : JsonValue()

class JsonBool private constructor(val value: Boolean) : JsonValue() {
    companion object {
        fun of(value: Boolean): JsonBool = throw UnsupportedOperationException("stub")
    }
}

class JsonNumber(val text: String) : JsonValue() {
    fun toIntOrNull(): Int? = throw UnsupportedOperationException("stub")
    fun toLongOrNull(): Long? = throw UnsupportedOperationException("stub")
    fun toDouble(): Double = throw UnsupportedOperationException("stub")

    companion object {
        fun of(value: Int): JsonNumber = throw UnsupportedOperationException("stub")
        fun of(value: Long): JsonNumber = throw UnsupportedOperationException("stub")
        fun of(value: Double): JsonNumber = throw UnsupportedOperationException("stub")
    }
}

class JsonString(val value: String) : JsonValue()

class JsonArray(elements: List<JsonValue>) : JsonValue(), List<JsonValue> by elements

class JsonObject(members: Map<String, JsonValue>) : JsonValue(), Map<String, JsonValue> by members {
    constructor(vararg members: Pair<String, JsonValue>) : this(members.toMap())
}

// The error and registration API (Protocol.kt, Bridge.kt).

class BridgeError(
    val code: Int,
    override val message: String,
    val data: JsonValue? = null,
) : Exception(message)

object ErrorCode {
    const val INVALID_PARAMS: Int = -32602
}

class Bridge {
    fun register(method: String, handler: suspend (params: JsonObject) -> JsonValue): Unit =
        throw UnsupportedOperationException("stub")

    fun unregister(method: String): Boolean = throw UnsupportedOperationException("stub")

    fun emit(event: String, data: JsonValue? = null): Unit = throw UnsupportedOperationException("stub")
}