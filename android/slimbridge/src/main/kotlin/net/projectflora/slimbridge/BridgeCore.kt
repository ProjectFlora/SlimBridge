//
// The protocol logic of the native side, without Android types, so that it
// runs in JVM unit tests. Bridge connects it to a WebView.
//

package net.projectflora.slimbridge

import java.util.WeakHashMap
import java.util.concurrent.Executor
import kotlin.coroutines.Continuation
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.startCoroutine

/** A method handler: receives `params` (an empty object when absent) and returns the result. */
internal typealias Handler = suspend (params: JsonObject) -> JsonValue

/**
 * The native side of the protocol for one web view: answers the page's
 * requests and runs the handshake of each page (spec sections 11 and 13).
 *
 * Every method runs on one thread, the main thread on Android. Handlers start
 * there; their results are handed back through [mainExecutor] before the
 * response is sent, wherever the handler resumed.
 *
 * @param mainExecutor runs completions on the thread that calls [receive].
 */
internal class BridgeCore(
    private val maxMessageSize: Int,
    private val onDiagnostic: ((Diagnostic) -> Unit)?,
    private val mainExecutor: Executor,
) {
    /** Where a response or event for one page goes. */
    fun interface Reply {
        /** Sends [text] to the page. Exceptions are reported as [Diagnostic.Kind.DELIVERY_ERROR]. */
        fun send(text: String)
    }

    /** The handshake state of one page (spec section 13.4). */
    private class PageState {
        /** The version fixed by the first hello result, or `null` while the handshake is not complete. */
        var version: Int? = null
    }

    private val handlers = HashMap<String, Handler>()

    /**
     * The origin allowlist of each module. A module without one is not callable
     * from any origin.
     */
    private val allowedOrigins = HashMap<String, OriginRule>()

    /**
     * The pages seen, by their identity (on Android, the main frame's
     * `JavaScriptReplyProxy`, one per JavaScript context). Weak, so that the
     * state of a page that is gone is released with it.
     */
    private val pages = WeakHashMap<Any, PageState>()

    private var detached = false

    init {
        require(maxMessageSize >= ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE) {
            "maxMessageSize must be at least ${ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE} bytes (spec section 10)"
        }
    }

    fun register(method: String, handler: Handler) {
        if (!ProtocolRules.isValidName(method)) {
            throw BridgeRegistrationException(
                BridgeRegistrationException.Reason.INVALID_NAME,
                method,
                "Not a valid method name: $method",
            )
        }
        if (method.startsWith(ProtocolRules.RESERVED_PREFIX)) {
            throw BridgeRegistrationException(
                BridgeRegistrationException.Reason.RESERVED_NAME,
                method,
                "The slimbridge module is reserved: $method",
            )
        }
        if (method in handlers) {
            throw BridgeRegistrationException(
                BridgeRegistrationException.Reason.ALREADY_REGISTERED,
                method,
                "A handler is already registered for $method",
            )
        }
        handlers[method] = handler
    }

    fun unregister(method: String): Boolean = handlers.remove(method) != null

    /**
     * Replaces the origin allowlist of [module]: the origins whose main frames
     * may call its methods. A module without an allowlist is not callable from
     * any origin.
     *
     * @throws BridgeRegistrationException with [BridgeRegistrationException.Reason.INVALID_MODULE]
     *   when [module] is not one lowerCamelCase segment, with
     *   [BridgeRegistrationException.Reason.RESERVED_NAME] for `slimbridge`,
     *   or with [BridgeRegistrationException.Reason.INVALID_ORIGIN] when an
     *   entry of [allowed] is not an origin. Nothing changes then.
     */
    fun setAllowedOrigins(module: String, allowed: AllowedOrigins) {
        if (!ProtocolRules.isValidModuleName(module)) {
            throw BridgeRegistrationException(
                BridgeRegistrationException.Reason.INVALID_MODULE,
                module,
                "Not a valid module name: $module",
            )
        }
        if (module == "slimbridge") {
            throw BridgeRegistrationException(
                BridgeRegistrationException.Reason.RESERVED_NAME,
                module,
                "The slimbridge module is reserved: $module",
            )
        }
        try {
            allowedOrigins[module] = OriginRule.parse(allowed)
        } catch (error: BridgeOriginException) {
            throw BridgeRegistrationException(
                BridgeRegistrationException.Reason.INVALID_ORIGIN,
                error.entry,
                error.message ?: "Not a valid origin: ${error.entry}",
            )
        }
    }

    /** Removes the origin allowlist of [module]: no origin may call it. Returns whether it had one. */
    fun removeAllowedOrigins(module: String): Boolean = allowedOrigins.remove(module) != null

    /** Stops answering: later messages are ignored, and handlers still running get no reply. */
    fun detach() {
        detached = true
        pages.clear()
    }

    /**
     * Handles one message from the page.
     *
     * @param text the message, or `null` when it is not a string.
     * @param isMainFrame whether it came from the main frame.
     * @param origin the sending frame's origin as the platform reports it, or
     *   `null` for an opaque origin.
     * @param page the identity of the sending page (its reply proxy on
     *   Android). Only main-frame pages get handshake state.
     * @param reply sends a response or event back to that page.
     */
    fun receive(text: String?, isMainFrame: Boolean, origin: String?, page: Any, reply: Reply) {
        if (detached) return
        var state: PageState? = null
        var isNewPage = false
        if (isMainFrame) {
            state = pages[page]
            if (state == null) {
                state = PageState()
                pages[page] = state
                isNewPage = true
            }
        }
        process(text, state, parseOrigin(origin), reply)
        // The native side can reach a page only once it has posted to the
        // native side, so the ready signal (spec section 13.4) goes out right
        // after the page's first message. A page whose first message was its
        // hello is already connected and ignores it.
        if (isNewPage) send(reply, ProtocolRules.event("slimbridge.ready"))
    }

    /** Applies the rows of spec section 11, in order, to one message. */
    private fun process(text: String?, page: PageState?, origin: WebOrigin?, reply: Reply) {
        if (text == null) {
            report(Diagnostic.Kind.INVALID_MESSAGE, "Dropped a message that is not a string")
            return
        }
        // Size limit before parsing (spec section 10.2).
        val size = ProtocolRules.utf8Size(text)
        if (size > maxMessageSize) {
            report(Diagnostic.Kind.MESSAGE_TOO_LARGE, "Dropped a message of $size bytes; the limit is $maxMessageSize")
            return
        }
        val value = try {
            JsonParser.parse(text)
        } catch (error: JsonParseException) {
            when (error.reason) {
                JsonParseException.Reason.SYNTAX ->
                    report(Diagnostic.Kind.PARSE_ERROR, "Dropped a message that is not valid JSON (-32700)", error)
                JsonParseException.Reason.DUPLICATE_MEMBER ->
                    report(Diagnostic.Kind.DUPLICATE_MEMBER, "Dropped a message with a duplicate member name", error)
                // Spec section 10: dropped like an oversized message. Not a
                // parse error: the text may be valid JSON.
                JsonParseException.Reason.TOO_DEEP ->
                    report(
                        Diagnostic.Kind.TOO_DEEP,
                        "Dropped a message nested deeper than ${JsonParser.MAX_DEPTH} levels",
                        error,
                    )
            }
            return
        }
        if (value !is JsonObject) {
            report(Diagnostic.Kind.NOT_AN_OBJECT, "Dropped a message whose top-level value is not an object")
            return
        }

        val hasEvent = "event" in value
        val hasResponse = "result" in value || "error" in value
        when {
            "method" in value -> processRequest(value, hasOtherKinds = hasEvent || hasResponse, page, origin, reply)
            page == null -> report(Diagnostic.Kind.NOT_MAIN_FRAME, "Dropped a message from a frame other than the main frame")
            hasEvent -> processEvent(value, hasOtherKinds = hasResponse, page)
            hasResponse -> processResponse(value)
            else -> report(Diagnostic.Kind.INVALID_MESSAGE, "Dropped a message that matches no kind")
        }
    }

    private fun processRequest(message: JsonObject, hasOtherKinds: Boolean, page: PageState?, origin: WebOrigin?, reply: Reply) {
        val id = (message["id"] as? JsonString)?.value
        if (id == null || !ProtocolRules.isValidId(id)) {
            report(Diagnostic.Kind.MISSING_ID, "Dropped a request without a valid id")
            return
        }
        if (hasOtherKinds) {
            sendError(reply, id, BridgeError(ErrorCode.INVALID_MESSAGE, "Invalid message: members of several kinds"))
            return
        }
        val method = (message["method"] as? JsonString)?.value
        if (method == null || !ProtocolRules.isValidName(method)) {
            sendError(reply, id, BridgeError(ErrorCode.INVALID_MESSAGE, "Invalid message: method is not a valid name"))
            return
        }
        val params = message["params"]
        if (params != null && params !is JsonObject) {
            sendError(reply, id, BridgeError(ErrorCode.INVALID_PARAMS, "Invalid params: params must be an object"))
            return
        }
        // Only the main frame is served, whatever its origin: the handshake
        // state belongs to the page. Checked before any method lookup (spec
        // section 9.2), hello included.
        if (page == null) {
            report(
                Diagnostic.Kind.NOT_MAIN_FRAME,
                "Answered a request from a frame other than the main frame (${origin ?: "null"}) with -32000",
            )
            sendError(
                reply,
                id,
                BridgeError(ErrorCode.ORIGIN_NOT_ALLOWED, "Origin not allowed: only the main frame may use the bridge"),
            )
            return
        }
        if (method == "slimbridge.hello") {
            hello(reply, id, params, page)
            return
        }
        if (page.version == null) {
            sendError(reply, id, BridgeError(ErrorCode.NOT_CONNECTED, "Not connected: the handshake is not complete"))
            return
        }
        // The origin check comes before the method lookup (spec section 9.2),
        // so that a disallowed origin cannot learn which methods exist. The
        // `slimbridge` module is not subject to the allowlist (spec section
        // 13.3); the reserved names are answered with -32601 below.
        val isReserved = method.startsWith(ProtocolRules.RESERVED_PREFIX)
        val allowed = allowedOrigins[ProtocolRules.moduleOf(method)]?.allows(origin) == true
        if (!isReserved && !allowed) {
            val originText = origin?.describe() ?: "null"
            report(
                Diagnostic.Kind.ORIGIN_NOT_ALLOWED,
                "Answered a request for $method from $originText with -32000: the origin is not allowed for the module ${ProtocolRules.moduleOf(method)}",
            )
            sendError(reply, id, BridgeError(ErrorCode.ORIGIN_NOT_ALLOWED, "Origin not allowed: $originText"))
            return
        }
        val handler = if (isReserved) null else handlers[method]
        if (handler == null) {
            sendError(reply, id, BridgeError(ErrorCode.METHOD_NOT_FOUND, "Method not found: $method"))
            return
        }
        dispatch(reply, id, handler, params ?: JsonObject.EMPTY)
    }

    /** Answers `slimbridge.hello` (spec sections 13.3 and 13.4). */
    private fun hello(reply: Reply, id: String, params: JsonObject?, page: PageState) {
        val offered = versions(params?.get("versions"))
        if (offered == null) {
            sendError(
                reply,
                id,
                BridgeError(
                    ErrorCode.INVALID_PARAMS,
                    "Invalid params: versions must be a non-empty array of unique positive integers",
                ),
            )
            return
        }
        val fixed = page.version
        if (fixed != null) {
            if (fixed in offered) {
                send(reply, ProtocolRules.successResponse(id, "{\"version\":$fixed}"))
            } else {
                sendError(reply, id, versionMismatch(listOf(fixed)))
            }
            return
        }
        val version = ProtocolRules.SUPPORTED_VERSIONS.filter { it in offered }.maxOrNull()
        if (version == null) {
            sendError(reply, id, versionMismatch(ProtocolRules.SUPPORTED_VERSIONS))
            return
        }
        page.version = version
        send(reply, ProtocolRules.successResponse(id, "{\"version\":$version}"))
    }

    /** The versions in a hello, or `null` unless they are a non-empty array of unique integers from 1 to 2147483647. */
    private fun versions(value: JsonValue?): Set<Int>? {
        if (value !is JsonArray || value.isEmpty()) return null
        val versions = HashSet<Int>()
        for (element in value) {
            val version = (element as? JsonNumber)?.toIntOrNull() ?: return null
            if (version < 1 || !versions.add(version)) return null
        }
        return versions
    }

    private fun versionMismatch(versions: List<Int>) = BridgeError(
        ErrorCode.UNSUPPORTED_PROTOCOL_VERSION,
        "Unsupported protocol version: no version in common",
        JsonObject("versions" to JsonArray(versions.map { JsonNumber.of(it) })),
    )

    private fun processEvent(message: JsonObject, hasOtherKinds: Boolean, page: PageState) {
        val name = (message["event"] as? JsonString)?.value
        if (hasOtherKinds || "id" in message || name == null || !ProtocolRules.isValidName(name)) {
            report(Diagnostic.Kind.INVALID_MESSAGE, "Dropped an invalid event")
            return
        }
        // `slimbridge.ready` is never sent to the native side: dropped as an
        // event with no listener (spec section 13.3).
        if (name == "slimbridge.ready") return
        if (page.version == null) {
            report(Diagnostic.Kind.RECEIVED_BEFORE_HANDSHAKE, "Dropped the event $name: the handshake is not complete")
            return
        }
        // There are no native event listeners, and `slimbridge.*` events never
        // reach the application: dropped silently (spec section 6).
    }

    private fun processResponse(message: JsonObject) {
        val id = (message["id"] as? JsonString)?.value
        if (id == null || !ProtocolRules.isValidId(id)) {
            report(Diagnostic.Kind.INVALID_MESSAGE, "Dropped a response without a valid id")
            return
        }
        if (("result" in message) == ("error" in message)) {
            report(Diagnostic.Kind.INVALID_MESSAGE, "Dropped a response with both result and error")
            return
        }
        val error = message["error"]
        if (error != null) {
            val valid = error is JsonObject &&
                (error["code"] as? JsonNumber)?.toIntOrNull() != null &&
                error["message"] is JsonString
            if (!valid) {
                report(Diagnostic.Kind.INVALID_MESSAGE, "Dropped a response with an invalid error object")
                return
            }
        }
        // The native side sends no requests yet, so no response can match one.
        report(Diagnostic.Kind.UNKNOWN_RESPONSE, "Dropped a response that matches no outstanding request: $id")
    }

    /** Runs [handler] and answers with its result or error once it finishes. */
    private fun dispatch(reply: Reply, id: String, handler: Handler, params: JsonObject) {
        val completion = Continuation<JsonValue>(EmptyCoroutineContext) { result ->
            // The handler may resume on any thread; the reply goes out from
            // the main thread, in the order the handlers finish.
            mainExecutor.execute {
                if (detached) return@execute
                result.fold(
                    onSuccess = { value -> sendResult(reply, id, value) },
                    onFailure = { error ->
                        if (error is BridgeError) {
                            sendError(reply, id, error)
                        } else {
                            report(Diagnostic.Kind.HANDLER_ERROR, "The handler of a request threw; answered with -32603", error)
                            sendError(reply, id, BridgeError(ErrorCode.INTERNAL_ERROR, "Internal error"))
                        }
                    },
                )
            }
        }
        // An exception thrown before the handler's first suspension reaches
        // the completion as a failure too.
        handler.startCoroutine(params, completion)
    }

    // Responses

    private fun sendResult(reply: Reply, id: String, value: JsonValue) {
        val response = StringBuilder("{\"id\":").append(JsonWriter.quoted(id)).append(",\"result\":")
        // The response object adds one level and its closing brace.
        when (writeBounded(value, response, JsonParser.MAX_DEPTH - 1, closing = 1)) {
            JsonWriter.Outcome.WRITTEN -> send(reply, response.append('}').toString())
            JsonWriter.Outcome.TOO_DEEP -> tooLarge(reply, id, "result", "nests deeper than ${JsonParser.MAX_DEPTH} levels")
            JsonWriter.Outcome.TOO_LARGE -> tooLarge(reply, id, "result", "exceeds $maxMessageSize bytes")
        }
    }

    private fun sendError(reply: Reply, id: String, error: BridgeError) {
        val response = StringBuilder("{\"id\":").append(JsonWriter.quoted(id))
            .append(",\"error\":{\"code\":").append(error.code).append(",\"message\":")
        val data = error.data
        // The message is written within the budget too, keeping room for the
        // two closing braces, so a huge message costs no more than the limit.
        val messageBudget = maxMessageSize - ProtocolRules.utf8Size(response) - 2
        val outcome = if (JsonWriter.writeString(error.message, response, messageBudget) < 0) {
            JsonWriter.Outcome.TOO_LARGE
        } else if (data == null) {
            JsonWriter.Outcome.WRITTEN
        } else {
            response.append(",\"data\":")
            // The error object and the response add two levels and two closing braces.
            writeBounded(data, response, JsonParser.MAX_DEPTH - 2, closing = 2)
        }
        when (outcome) {
            JsonWriter.Outcome.WRITTEN -> send(reply, response.append("}}").toString())
            JsonWriter.Outcome.TOO_DEEP -> tooLarge(reply, id, "error", "nests deeper than ${JsonParser.MAX_DEPTH} levels")
            JsonWriter.Outcome.TOO_LARGE -> tooLarge(reply, id, "error", "exceeds $maxMessageSize bytes")
        }
    }

    /**
     * Writes [value] after the start of a response in [response], within the
     * size limit for the whole response (spec section 10.1), counting the
     * [closing] bytes still to come. Writing stops as soon as the limit is
     * passed, so a value that is large only as text never fills the memory.
     */
    private fun writeBounded(value: JsonValue, response: StringBuilder, maxDepth: Int, closing: Int): JsonWriter.Outcome {
        val budget = maxMessageSize - ProtocolRules.utf8Size(response) - closing
        if (budget < 0) return JsonWriter.Outcome.TOO_LARGE
        return JsonWriter.write(value, response, maxDepth, budget)
    }

    /** Answers with -32003 in place of a response over the size or depth limit (spec section 10.1). */
    private fun tooLarge(reply: Reply, id: String, what: String, why: String) {
        report(Diagnostic.Kind.RESPONSE_TOO_LARGE, "The $what for $id $why; answered with -32003")
        val replacement = BridgeError(ErrorCode.MESSAGE_TOO_LARGE, "Message too large: the $what $why")
        send(reply, ProtocolRules.errorResponse(id, replacement))
    }

    private fun send(reply: Reply, text: String) {
        // A diagnostic callback may have detached the bridge while this
        // message was being processed: nothing goes out after a detach.
        if (detached) return
        try {
            reply.send(text)
        } catch (error: RuntimeException) {
            report(Diagnostic.Kind.DELIVERY_ERROR, "A message to the page could not be delivered", error)
        }
    }

    /**
     * Parses the origin the platform reports for the sending frame, or returns
     * `null` for an opaque origin (an empty scheme or host, such as a page
     * loaded without a base URL). The platform reports the origin as
     * `scheme://host` or `scheme://host:port`; it is parsed with the same
     * rules as an entry of an allowlist, so the two compare exactly. An origin
     * the platform reports in another form (an opaque origin, for example) is
     * treated as opaque: it matches no entry, and only
     * [AllowedOrigins.AnyOrigin] allows it.
     */
    private fun parseOrigin(text: String?): WebOrigin? {
        if (text.isNullOrEmpty()) return null
        return WebOrigin.parse(text)
    }

    private fun report(kind: Diagnostic.Kind, message: String, cause: Throwable? = null) {
        try {
            onDiagnostic?.invoke(Diagnostic(kind, message, cause))
        } catch (_: RuntimeException) {
            // A bad message must never stop the receiver (spec section 11):
            // a callback that throws neither skips the response that follows
            // the report nor escapes into the WebView's message callback.
        }
    }
}
