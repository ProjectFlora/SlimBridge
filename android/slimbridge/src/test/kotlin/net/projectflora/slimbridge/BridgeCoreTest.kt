package net.projectflora.slimbridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.time.Duration
import kotlin.coroutines.Continuation
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.resume
import kotlin.coroutines.startCoroutine
import kotlin.coroutines.suspendCoroutine

class BridgeCoreTest {
    /** Completions waiting for the "main thread", run by [runMain]. */
    private val mainQueue = ArrayDeque<Runnable>()
    private val diagnostics = mutableListOf<Diagnostic>()

    /** A [CallTimer] whose tasks the test fires by hand, for the timeout tests. */
    private class FakeTimer : CallTimer {
        private class Task(val onTimeout: () -> Unit) : ScheduledCall {
            var cancelled = false
            override fun cancel() {
                cancelled = true
            }
        }

        val tasks = mutableListOf<Task>()

        override fun schedule(delayMillis: Long, onTimeout: () -> Unit): ScheduledCall =
            Task(onTimeout).also { tasks.add(it) }

        /** Runs every task that has not been cancelled, in scheduling order. */
        fun fireAll() {
            val due = tasks.filter { !it.cancelled }
            tasks.clear()
            due.forEach { it.onTimeout() }
        }

        fun cleared() = tasks.isNotEmpty() && tasks.all { it.cancelled }
    }

    private val timer = FakeTimer()

    /** A timer whose tasks never fire, for cores that do not test timeouts. */
    private val noTimer = CallTimer { _, _ -> ScheduledCall { } }

    private val core = BridgeCore(
        maxMessageSize = ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE,
        onDiagnostic = { diagnostics.add(it) },
        mainExecutor = { mainQueue.addLast(it) },
        callTimer = timer,
    )

    /**
     * The modules the tests use, allowed for the test page's origin: a module
     * without an allowlist is not callable from any origin, so the tests that
     * reach a handler allow it first, as the Apple adapter's tests do. The
     * channel origin rules admit the test page's origin too, as
     * `Bridge.attach` gives them: the hook tests hook pages inside and
     * outside them. Delivery is closed by default too, so the tests that send
     * events and calls need the page's origin on the delivery allowlist.
     */
    @Before
    fun allowTestModules() {
        allowTestOrigin(core, "app", "camera", "device", "math")
        core.setDeliveryAllowedOrigins(AllowedOrigins.Origins(setOf(TEST_ORIGIN)))
        core.setChannelOriginRules(setOf(TEST_ORIGIN))
    }

    /** Allows the test page's origin for [modules] of [core]. */
    private fun allowTestOrigin(core: BridgeCore, vararg modules: String) {
        for (module in modules) {
            core.setAllowedOrigins(module, AllowedOrigins.Origins(setOf(TEST_ORIGIN)))
        }
    }

    /** One page: what the core sent to it. */
    private class Page {
        /** Everything except the pings of the connection check. */
        val sent = mutableListOf<String>()

        /** The ids of the pings (spec section 13.4) that the page has not answered yet. */
        val pings = ArrayDeque<String>()
        val reply = BridgeCore.Reply { text ->
            if ("slimbridge.ping" in text) pings.addLast(text.split('"')[3]) else sent.add(text)
        }
    }

    private val page = Page()

    private fun runMain() {
        while (mainQueue.isNotEmpty()) mainQueue.removeFirst().run()
    }

    private fun receive(text: String?, page: Page = this.page, isMainFrame: Boolean = true) {
        core.receive(text, isMainFrame, TEST_ORIGIN, page, page.reply)
        runMain()
        answerPings(page)
    }

    /** Answers the pings that [page] received, as a connected page does. */
    private fun answerPings(page: Page = this.page, core: BridgeCore = this.core, origin: String? = TEST_ORIGIN) {
        while (page.pings.isNotEmpty()) {
            val id = page.pings.removeFirst()
            val answer = """{"id":"$id","error":{"code":-32601,"message":"Method not found: slimbridge.ping"}}"""
            core.receive(answer, true, origin, page, page.reply)
        }
        runMain()
    }

    /** The messages sent to [page] after the hello result and the ready event. */
    private fun connect(page: Page = this.page): MutableList<String> {
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", page)
        assertEquals(listOf("""{"id":"js-1","result":{"version":1}}""", READY), page.sent)
        page.sent.clear()
        return page.sent
    }

    private fun kinds() = diagnostics.map { it.kind }

    @Test
    fun answersHelloWithTheHighestCommonVersionThenSendsReady() {
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[2,1]}}""")
        assertEquals(listOf("""{"id":"js-1","result":{"version":1}}""", READY), page.sent)
    }

    @Test
    fun sendsReadyOncePerPage() {
        receive("""{"id":"js-1","method":"device.getInfo"}""")
        receive("""{"id":"js-2","method":"device.getInfo"}""")
        val notConnected = """{"id":"js-%s","error":{"code":-32004,"message":"Not connected: the handshake is not complete"}}"""
        assertEquals(listOf(notConnected.format(1), READY, notConnected.format(2)), page.sent)
        // A new page (a new reply proxy) starts over.
        val next = Page()
        connect(next)
    }

    @Test
    fun conformanceHoldDefersTheHandshakeUntilSendReady() {
        core.holdReady()
        // The page's hello is recorded but not answered, and no ready goes out.
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""")
        assertTrue(page.sent.isEmpty())
        // A second hello (the page retrying) is also not answered while held.
        receive("""{"id":"js-2","method":"slimbridge.hello","params":{"versions":[1]}}""")
        assertTrue(page.sent.isEmpty())
        // Releasing the hold sends the ready signal over the held channel.
        core.sendReady()
        runMain()
        assertEquals(listOf(READY), page.sent)
        // The next hello completes the handshake and is answered; no second ready.
        receive("""{"id":"js-3","method":"slimbridge.hello","params":{"versions":[1]}}""")
        assertEquals(listOf(READY, """{"id":"js-3","result":{"version":1}}"""), page.sent)
    }

    @Test
    fun conformanceSendReadyBeforeThePagePostsTakesEffectOnItsFirstMessage() {
        core.holdReady()
        // No page has posted: the request is remembered, the hold stays armed.
        core.sendReady()
        assertTrue(page.sent.isEmpty())
        // The page's first message gives us a channel: ready goes out, and the
        // hello itself is still not answered.
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""")
        assertEquals(listOf(READY), page.sent)
        // The next hello is answered; no second ready.
        receive("""{"id":"js-2","method":"slimbridge.hello","params":{"versions":[1]}}""")
        assertEquals(listOf(READY, """{"id":"js-2","result":{"version":1}}"""), page.sent)
    }

    @Test
    fun conformanceSendReadyWithoutAHoldDoesNothing() {
        core.sendReady()
        assertTrue(page.sent.isEmpty())
        // The normal flow is untouched: hello answered, then ready.
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""")
        assertEquals(listOf("""{"id":"js-1","result":{"version":1}}""", READY), page.sent)
    }

    @Test
    fun answersVersionMismatch() {
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[2,3]}}""")
        assertEquals(
            """{"id":"js-1","error":{"code":-32005,"message":"Unsupported protocol version: no version in common","data":{"versions":[1]}}}""",
            page.sent[0],
        )
        // A mismatch does not complete the handshake.
        receive("""{"id":"js-2","method":"device.getInfo"}""")
        assertTrue(page.sent.last().contains("-32004"))
    }

    @Test
    fun keepsTheFixedVersionForLaterHellos() {
        val sent = connect()
        receive("""{"id":"b-1","method":"slimbridge.hello","params":{"versions":[1,2]}}""")
        receive("""{"id":"b-2","method":"slimbridge.hello","params":{"versions":[2]}}""")
        assertEquals(
            listOf(
                """{"id":"b-1","result":{"version":1}}""",
                """{"id":"b-2","error":{"code":-32005,"message":"Unsupported protocol version: no version in common","data":{"versions":[1]}}}""",
            ),
            sent,
        )
    }

    @Test
    fun readsVersionsByValue() {
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1.0]}}""")
        assertEquals("""{"id":"js-1","result":{"version":1}}""", page.sent[0])
    }

    @Test
    fun rejectsInvalidHelloParams() {
        listOf(
            "", ""","params":{}""", ""","params":{"versions":[]}""", ""","params":{"versions":1}""",
            ""","params":{"versions":[0]}""", ""","params":{"versions":[1,1]}""", ""","params":{"versions":["1"]}""",
            ""","params":{"versions":[1.5]}""", ""","params":{"versions":[2147483648]}""",
        ).forEach { params ->
            val page = Page()
            receive("""{"id":"js-1","method":"slimbridge.hello"$params}""", page)
            assertEquals(
                params,
                """{"id":"js-1","error":{"code":-32602,"message":"Invalid params: versions must be a non-empty array of unique positive integers"}}""",
                page.sent[0],
            )
        }
    }

    @Test
    fun answersWithTheHandlerResult() {
        core.register("math.add") { params ->
            val a = (params["a"] as JsonNumber).toIntOrNull()!!
            val b = (params["b"] as JsonNumber).toIntOrNull()!!
            JsonNumber.of(a + b)
        }
        val sent = connect()
        receive("""{"id":"js-2","method":"math.add","params":{"a":1,"b":2}}""")
        assertEquals(listOf("""{"id":"js-2","result":3}"""), sent)
    }

    @Test
    fun passesAnEmptyObjectForAbsentParams() {
        var received: JsonObject? = null
        core.register("device.getInfo") { params ->
            received = params
            JsonNull
        }
        val sent = connect()
        receive("""{"id":"js-2","method":"device.getInfo"}""")
        assertEquals(JsonObject.EMPTY, received)
        assertEquals(listOf("""{"id":"js-2","result":null}"""), sent)
    }

    @Test
    fun answersSuspendedHandlersWhenTheyFinish() {
        val waiting = mutableListOf<Continuation<JsonValue>>()
        core.register("app.wait") { suspendCoroutine { waiting.add(it) } }
        val sent = connect()
        receive("""{"id":"js-2","method":"app.wait"}""")
        receive("""{"id":"js-3","method":"app.wait"}""")
        assertEquals(emptyList<String>(), sent)
        // Out of order (spec section 4: the callee may answer in any order).
        waiting[1].resume(JsonString("second"))
        runMain()
        waiting[0].resume(JsonString("first"))
        runMain()
        assertEquals(listOf("""{"id":"js-3","result":"second"}""", """{"id":"js-2","result":"first"}"""), sent)
    }

    @Test
    fun answersWithTheHandlersBridgeError() {
        core.register("camera.takePhoto") {
            throw BridgeError(1001, "Camera permission denied", JsonObject("permission" to JsonString("camera")))
        }
        val sent = connect()
        receive("""{"id":"js-2","method":"camera.takePhoto"}""")
        assertEquals(
            listOf("""{"id":"js-2","error":{"code":1001,"message":"Camera permission denied","data":{"permission":"camera"}}}"""),
            sent,
        )
        assertEquals(emptyList<Diagnostic.Kind>(), kinds())
    }

    @Test
    fun hidesOtherHandlerErrors() {
        core.register("app.crash") { throw IllegalStateException("secret detail") }
        val sent = connect()
        receive("""{"id":"js-2","method":"app.crash"}""")
        assertEquals(listOf("""{"id":"js-2","error":{"code":-32603,"message":"Internal error"}}"""), sent)
        assertEquals(listOf(Diagnostic.Kind.HANDLER_ERROR), kinds())
        assertEquals("secret detail", diagnostics[0].cause?.message)
    }

    @Test
    fun answersMethodNotFound() {
        val sent = connect()
        receive("""{"id":"js-2","method":"camera.zoom"}""")
        receive("""{"id":"js-3","method":"slimbridge.other"}""")
        assertEquals(
            listOf(
                """{"id":"js-2","error":{"code":-32601,"message":"Method not found: camera.zoom"}}""",
                """{"id":"js-3","error":{"code":-32601,"message":"Method not found: slimbridge.other"}}""",
            ),
            sent,
        )
    }

    @Test
    fun unregisteredMethodsAreNotFound() {
        core.register("math.add") { JsonNull }
        assertTrue(core.unregister("math.add"))
        val sent = connect()
        receive("""{"id":"js-2","method":"math.add"}""")
        assertTrue(sent[0].contains("-32601"))
    }

    @Test
    fun answersRequestsBeforeTheHandshakeWithNotConnected() {
        core.register("math.add") { JsonNull }
        receive("""{"id":"js-1","method":"math.add"}""")
        assertEquals(
            """{"id":"js-1","error":{"code":-32004,"message":"Not connected: the handshake is not complete"}}""",
            page.sent[0],
        )
    }

    @Test
    fun answersInvalidRequests() {
        val sent = connect()
        receive("""{"id":"js-2","method":"getInfo"}""")
        receive("""{"id":"js-3","method":"device.getInfo","params":[],"event":"device.changed"}""")
        receive("""{"id":"js-4","method":"device.getInfo","params":[0.8]}""")
        receive("""{"id":"js-5","method":"device.getInfo","params":null}""")
        receive("""{"id":"js-6","method":1}""")
        assertEquals(
            listOf(
                """{"id":"js-2","error":{"code":-32600,"message":"Invalid message: method is not a valid name"}}""",
                """{"id":"js-3","error":{"code":-32600,"message":"Invalid message: members of several kinds"}}""",
                """{"id":"js-4","error":{"code":-32602,"message":"Invalid params: params must be an object"}}""",
                """{"id":"js-5","error":{"code":-32602,"message":"Invalid params: params must be an object"}}""",
                """{"id":"js-6","error":{"code":-32600,"message":"Invalid message: method is not a valid name"}}""",
            ),
            sent,
        )
    }

    @Test
    fun dropsMalformedMessages() {
        val sent = connect()
        receive("{not json")
        receive("""{"id":"js-2","method":"device.getInfo","id":"js-3"}""")
        receive("[]")
        receive("""{"method":"device.getInfo"}""")
        receive("""{"id":1,"method":"device.getInfo"}""")
        receive("""{"id":"js 2","method":"device.getInfo"}""")
        receive("""{"foo":1}""")
        receive(null)
        assertEquals(emptyList<String>(), sent)
        assertEquals(
            listOf(
                Diagnostic.Kind.PARSE_ERROR,
                Diagnostic.Kind.DUPLICATE_MEMBER,
                Diagnostic.Kind.NOT_AN_OBJECT,
                Diagnostic.Kind.MISSING_ID,
                Diagnostic.Kind.MISSING_ID,
                Diagnostic.Kind.MISSING_ID,
                Diagnostic.Kind.INVALID_MESSAGE,
                Diagnostic.Kind.INVALID_MESSAGE,
            ),
            kinds(),
        )
    }

    @Test
    fun ignoresUnknownMembers() {
        core.register("device.getInfo") { JsonString("ok") }
        val sent = connect()
        receive("""{"id":"js-2","method":"device.getInfo","extra":{"a":1}}""")
        assertEquals(listOf("""{"id":"js-2","result":"ok"}"""), sent)
    }

    @Test
    fun handlesEvents() {
        val early = Page()
        receive("""{"event":"page.changed"}""", early)
        assertEquals(listOf(Diagnostic.Kind.RECEIVED_BEFORE_HANDSHAKE), kinds())
        assertEquals(listOf(READY), early.sent)
        diagnostics.clear()
        val sent = connect()
        receive("""{"event":"page.changed","data":null}""")
        receive("""{"event":"slimbridge.ready"}""")
        assertEquals(emptyList<Diagnostic.Kind>(), kinds())
        receive("""{"event":"page.changed","id":"x"}""")
        receive("""{"event":"Page"}""")
        receive("""{"event":"page.changed","result":1}""")
        assertEquals(List(3) { Diagnostic.Kind.INVALID_MESSAGE }, kinds())
        assertEquals(emptyList<String>(), sent)
    }

    @Test
    fun dropsResponses() {
        val sent = connect()
        receive("""{"id":"native-1","result":1}""")
        receive("""{"id":"native-1","error":{"code":-32601,"message":"x"}}""")
        receive("""{"id":"native-1","result":1,"error":{"code":1,"message":"x"}}""")
        receive("""{"id":null,"error":{"code":1,"message":"x"}}""")
        receive("""{"id":"native-1","error":{"code":1.5,"message":"x"}}""")
        assertEquals(emptyList<String>(), sent)
        assertEquals(
            listOf(
                Diagnostic.Kind.UNKNOWN_RESPONSE,
                Diagnostic.Kind.UNKNOWN_RESPONSE,
                Diagnostic.Kind.INVALID_MESSAGE,
                Diagnostic.Kind.INVALID_MESSAGE,
                Diagnostic.Kind.INVALID_MESSAGE,
            ),
            kinds(),
        )
    }

    @Test
    fun refusesSubframes() {
        core.register("math.add") { JsonNull }
        val frame = Page()
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", frame, isMainFrame = false)
        receive("""{"id":"js-2","method":"math.add"}""", frame, isMainFrame = false)
        receive("""{"event":"page.changed"}""", frame, isMainFrame = false)
        val refused = """{"id":"js-%s","error":{"code":-32000,"message":"Origin not allowed: only the main frame may use the bridge"}}"""
        // No ready event: subframes have no handshake.
        assertEquals(listOf(refused.format(1), refused.format(2)), frame.sent)
        assertEquals(List(3) { Diagnostic.Kind.NOT_MAIN_FRAME }, kinds())
        // A subframe does not affect the main frame's handshake.
        connect()
    }

    @Test
    fun servesOnlyTheOriginsOnTheModuleAllowlist() {
        // `math` allows the test origin (allowTestModules); `guarded` has no
        // allowlist, so no origin may call it.
        core.register("math.add") { params ->
            val a = (params["a"] as JsonNumber).toIntOrNull()!!
            val b = (params["b"] as JsonNumber).toIntOrNull()!!
            JsonNumber.of(a + b)
        }
        core.register("guarded.echo") { JsonString("ok") }
        val sent = connect()
        receive("""{"id":"js-2","method":"math.add","params":{"a":1,"b":2}}""")
        receive("""{"id":"js-3","method":"guarded.echo"}""")
        // A disallowed origin gets -32000 for methods that do not exist too,
        // so it cannot learn which ones do (spec section 9.2): the check comes
        // before the method lookup.
        receive("""{"id":"js-4","method":"guarded.missing"}""")
        val originNotAllowed = """{"id":"js-%s","error":{"code":-32000,"message":"Origin not allowed: $TEST_ORIGIN"}}"""
        assertEquals(listOf("""{"id":"js-2","result":3}""", originNotAllowed.format(3), originNotAllowed.format(4)), sent)
        assertEquals(List(2) { Diagnostic.Kind.ORIGIN_NOT_ALLOWED }, kinds())
    }

    @Test
    fun allowsAnyOriginWhenTheModuleAllowsIt() {
        core.setAllowedOrigins("open", AllowedOrigins.AnyOrigin)
        core.register("open.echo") { JsonString("ok") }
        val sent = connect()
        receive("""{"id":"js-2","method":"open.echo"}""")
        assertEquals(listOf("""{"id":"js-2","result":"ok"}"""), sent)
        // An opaque origin (the platform reports none) is allowed too.
        core.receive("""{"id":"js-3","method":"open.echo"}""", true, null, page, page.reply)
        runMain()
        assertEquals(listOf("""{"id":"js-2","result":"ok"}""", """{"id":"js-3","result":"ok"}"""), sent)
    }

    @Test
    fun refusesOpaqueOriginsForExactAllowlists() {
        core.register("math.add") { JsonNull }
        // The handshake is not subject to allowlists, so it completes...
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""")
        page.sent.clear()
        // ...but a request from an opaque origin matches no entry.
        core.receive("""{"id":"js-2","method":"math.add"}""", true, null, page, page.reply)
        runMain()
        assertEquals(
            listOf("""{"id":"js-2","error":{"code":-32000,"message":"Origin not allowed: null"}}"""),
            page.sent,
        )
        assertEquals(listOf(Diagnostic.Kind.ORIGIN_NOT_ALLOWED), kinds())
    }

    @Test
    fun removesAnAllowlistSoNoOriginMayCallTheModule() {
        core.setAllowedOrigins("temp", AllowedOrigins.Origins(setOf(TEST_ORIGIN)))
        core.register("temp.echo") { JsonString("ok") }
        val sent = connect()
        receive("""{"id":"js-2","method":"temp.echo"}""")
        assertEquals(listOf("""{"id":"js-2","result":"ok"}"""), sent)
        assertTrue(core.removeAllowedOrigins("temp"))
        receive("""{"id":"js-3","method":"temp.echo"}""")
        assertEquals(
            listOf(
                """{"id":"js-2","result":"ok"}""",
                """{"id":"js-3","error":{"code":-32000,"message":"Origin not allowed: $TEST_ORIGIN"}}""",
            ),
            sent,
        )
        // Removing again reports that the module had none.
        assertTrue(!core.removeAllowedOrigins("temp"))
    }

    @Test
    fun checksOriginAllowlistRegistrations() {
        val reasons = listOf("Math", "math.add", "my-module", "", "slimbridge").map { module ->
            assertThrows(BridgeRegistrationException::class.java) {
                core.setAllowedOrigins(module, AllowedOrigins.AnyOrigin)
            }.reason
        }
        assertEquals(
            listOf(
                BridgeRegistrationException.Reason.INVALID_MODULE,
                BridgeRegistrationException.Reason.INVALID_MODULE,
                BridgeRegistrationException.Reason.INVALID_MODULE,
                BridgeRegistrationException.Reason.INVALID_MODULE,
                BridgeRegistrationException.Reason.RESERVED_NAME,
            ),
            reasons,
        )
        // An entry that is not an origin.
        assertEquals(
            BridgeRegistrationException.Reason.INVALID_ORIGIN,
            assertThrows(BridgeRegistrationException::class.java) {
                core.setAllowedOrigins("math", AllowedOrigins.Origins(setOf("https://app.example", "app.example")))
            }.reason,
        )
        // A bracketed host that is not an IPv6 address.
        assertEquals(
            BridgeRegistrationException.Reason.INVALID_ORIGIN,
            assertThrows(BridgeRegistrationException::class.java) {
                core.setAllowedOrigins("math", AllowedOrigins.Origins(setOf("https://[abcd]")))
            }.reason,
        )
        // The allowlist does not change when the registration throws: `math`
        // still allows the test origin, so the request passes the origin check
        // and gets -32601 for the method that is not registered.
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""")
        page.sent.clear()
        receive("""{"id":"js-2","method":"math.add"}""")
        assertTrue(page.sent[0].contains("-32601"))
    }

    @Test
    fun dropsOversizedMessagesBeforeParsing() {
        val sent = connect()
        val padding = "x".repeat(ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE)
        receive("""{"id":"js-2","method":"device.getInfo","params":{"p":"$padding"}}""")
        assertEquals(emptyList<String>(), sent)
        assertEquals(listOf(Diagnostic.Kind.MESSAGE_TOO_LARGE), kinds())
    }

    @Test
    fun acceptsMessagesAtTheLimit() {
        core.register("app.echo") { JsonString("ok") }
        val sent = connect()
        val prefix = """{"id":"js-2","method":"app.echo","params":{"p":""""
        val suffix = "\"}}"
        // Multibyte characters count in UTF-8 bytes: "é" is 2.
        val remaining = ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE - prefix.length - suffix.length
        val text = prefix + "é".repeat(remaining / 2) + "a".repeat(remaining % 2) + suffix
        assertEquals(ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE.toLong(), ProtocolRules.utf8Size(text))
        receive(text)
        assertEquals(listOf("""{"id":"js-2","result":"ok"}"""), sent)
    }

    @Test
    fun dropsMessagesNestedTooDeep() {
        val sent = connect()
        receive("""{"id":"js-2","method":"app.echo","params":{"p":${"[".repeat(511)}${"]".repeat(511)}}}""")
        assertEquals(emptyList<String>(), sent) // 513 levels: dropped, not answered
        receive("""{"id":"js-3","method":"app.echo","params":{"p":${"[".repeat(510)}${"]".repeat(510)}}}""")
        assertEquals(listOf("""{"id":"js-3","error":{"code":-32601,"message":"Method not found: app.echo"}}"""), sent)
        assertEquals(listOf(Diagnostic.Kind.TOO_DEEP), kinds().filter { it == Diagnostic.Kind.TOO_DEEP })
    }

    @Test
    fun replacesOversizedResults() {
        core.register("app.big") { JsonString("x".repeat(ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE)) }
        core.register("app.bigError") { throw BridgeError(1, "big", JsonString("x".repeat(ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE))) }
        core.register("app.deep") {
            var value: JsonValue = JsonArray()
            repeat(511) { value = JsonArray(value) }
            value // 512 levels, inside the response object: 513
        }
        val sent = connect()
        receive("""{"id":"js-2","method":"app.big"}""")
        receive("""{"id":"js-3","method":"app.bigError"}""")
        receive("""{"id":"js-4","method":"app.deep"}""")
        assertEquals(
            listOf(
                """{"id":"js-2","error":{"code":-32003,"message":"Message too large: the result exceeds 1048576 bytes"}}""",
                """{"id":"js-3","error":{"code":-32003,"message":"Message too large: the error exceeds 1048576 bytes"}}""",
                """{"id":"js-4","error":{"code":-32003,"message":"Message too large: the result nests deeper than 512 levels"}}""",
            ),
            sent,
        )
        assertEquals(List(3) { Diagnostic.Kind.RESPONSE_TOO_LARGE }, kinds())
    }

    @Test
    fun acceptsResultsAtTheDepthLimit() {
        core.register("app.deep") {
            var value: JsonValue = JsonArray()
            repeat(510) { value = JsonArray(value) }
            value // 511 levels, inside the response object: 512
        }
        val sent = connect()
        receive("""{"id":"js-2","method":"app.deep"}""")
        assertEquals("""{"id":"js-2","result":${"[".repeat(511)}${"]".repeat(511)}}""", sent.single())
    }

    @Test
    fun keepsPayloadsUnchanged() {
        core.register("app.echo") { params -> params["text"]!! }
        val sent = connect()
        receive("""{"id":"js-2","method":"app.echo","params":{"text":"quote \" backslash \\ newline \n emoji 😀 lone \udc00 日本語"}}""")
        assertEquals("""{"id":"js-2","result":"quote \" backslash \\ newline \n emoji 😀 lone \udc00 日本語"}""", sent.single())
    }

    @Test
    fun stopsAnsweringAfterDetach() {
        val waiting = mutableListOf<Continuation<JsonValue>>()
        core.register("app.wait") { suspendCoroutine { waiting.add(it) } }
        val sent = connect()
        receive("""{"id":"js-2","method":"app.wait"}""")
        core.detach()
        waiting[0].resume(JsonNull)
        runMain()
        receive("""{"id":"js-3","method":"slimbridge.hello","params":{"versions":[1]}}""")
        assertEquals(emptyList<String>(), sent)
    }

    @Test
    fun replacesResultsThatAreLargeOnlyAsText() {
        core.register("app.shared") {
            var value: JsonValue = JsonString("x".repeat(100))
            repeat(30) { value = JsonArray(List(10) { _ -> value }) }
            value
        }
        val sent = connect()
        receive("""{"id":"js-2","method":"app.shared"}""")
        assertEquals(
            listOf("""{"id":"js-2","error":{"code":-32003,"message":"Message too large: the result exceeds 1048576 bytes"}}"""),
            sent,
        )
    }

    @Test
    fun replacesErrorsWithHugeMessages() {
        core.register("app.loud") { throw BridgeError(1, "\u0001".repeat(2_000_000)) }
        val sent = connect()
        receive("""{"id":"js-2","method":"app.loud"}""")
        assertEquals(
            listOf("""{"id":"js-2","error":{"code":-32003,"message":"Message too large: the error exceeds 1048576 bytes"}}"""),
            sent,
        )
    }

    @Test
    fun rejectsHelloVersionsWithManyDigitsQuickly() {
        val start = System.nanoTime()
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1${"0".repeat(900_000)}]}}""")
        assertTrue(page.sent[0].contains("-32602"))
        assertTrue(System.nanoTime() - start < 2_000_000_000L)
    }

    @Test
    fun acceptsResultsAtTheSizeLimit() {
        val envelope = """{"id":"js-2","result":""}""".length
        core.register("app.fit") { JsonString("x".repeat(ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE - envelope)) }
        core.register("app.over") { JsonString("x".repeat(ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE - envelope + 1)) }
        val sent = connect()
        receive("""{"id":"js-2","method":"app.fit"}""")
        receive("""{"id":"js-2","method":"app.over"}""")
        assertEquals(ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE.toLong(), ProtocolRules.utf8Size(sent[0]))
        assertTrue(sent[1].contains("-32003"))
    }

    @Test
    fun keepsAnsweringWhenTheDiagnosticCallbackThrows() {
        val throwing = BridgeCore(ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE, { throw IllegalStateException("app bug") }, { it.run() }, noTimer)
        allowTestOrigin(throwing, "app")
        throwing.register("app.crash") { throw IllegalStateException("boom") }
        val page = Page()
        throwing.receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", true, TEST_ORIGIN, page, page.reply)
        throwing.receive("{", true, TEST_ORIGIN, page, page.reply)
        throwing.receive("""{"id":"js-2","method":"app.crash"}""", true, TEST_ORIGIN, page, page.reply)
        assertEquals(
            listOf(
                """{"id":"js-1","result":{"version":1}}""",
                READY,
                """{"id":"js-2","error":{"code":-32603,"message":"Internal error"}}""",
            ),
            page.sent,
        )
    }

    @Test
    fun sendsNothingOnceADiagnosticCallbackDetaches() {
        lateinit var detaching: BridgeCore
        detaching = BridgeCore(ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE, { detaching.detach() }, { it.run() }, noTimer)
        allowTestOrigin(detaching, "app")
        detaching.register("app.crash") { throw IllegalStateException("boom") }
        val page = Page()
        detaching.receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", true, TEST_ORIGIN, page, page.reply)
        page.sent.clear()
        // HANDLER_ERROR is reported before the -32603 response, and the callback detaches.
        detaching.receive("""{"id":"js-2","method":"app.crash"}""", true, TEST_ORIGIN, page, page.reply)
        // A malformed first message of a new page: no ready event after the detach.
        val next = Page()
        detaching.receive("{", true, TEST_ORIGIN, next, next.reply)
        assertEquals(emptyList<String>(), page.sent)
        assertEquals(emptyList<String>(), next.sent)
    }

    @Test
    fun reportsDeliveryErrors() {
        val failing = BridgeCore.Reply { throw IllegalStateException("frame gone") }
        core.receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", true, null, Any(), failing)
        // The hello result, the ping, and the ready signal.
        assertEquals(List(3) { Diagnostic.Kind.DELIVERY_ERROR }, kinds())
    }

    @Test
    fun checksRegistrations() {
        core.register("math.add") { JsonNull }
        val reasons = listOf("math", "Math.add", "slimbridge.hello", "math.add").map { name ->
            assertThrows(BridgeRegistrationException::class.java) { core.register(name) { JsonNull } }.reason
        }
        assertEquals(
            listOf(
                BridgeRegistrationException.Reason.INVALID_NAME,
                BridgeRegistrationException.Reason.INVALID_NAME,
                BridgeRegistrationException.Reason.RESERVED_NAME,
                BridgeRegistrationException.Reason.ALREADY_REGISTERED,
            ),
            reasons,
        )
    }

    @Test
    fun refusesASizeLimitBelowOneMebibyte() {
        assertThrows(IllegalArgumentException::class.java) { BridgeCore(1_048_575, null, { it.run() }, noTimer) }
        BridgeCore(2_000_000, null, { it.run() }, noTimer)
    }

    // --- native → JS: emit and call (spec sections 6, 9.3, 12, 13.6) ---

    /** The outcome of a [BridgeCore.call] started by [startCall], set when it settles. */
    private class CallOutcome {
        var result: Result<JsonValue>? = null
    }

    /**
     * Starts [BridgeCore.call] on the test thread and returns its outcome, which
     * the test settles by sending the page's response, firing the timer, or
     * moving the page on. The call runs with an empty coroutine context, so a
     * settlement resumes it synchronously.
     */
    private fun startCall(method: String, params: JsonObject? = null, timeout: Duration? = null): CallOutcome {
        val outcome = CallOutcome()
        suspend { core.call(method, params, timeout) }.startCoroutine(object : Continuation<JsonValue> {
            override val context = EmptyCoroutineContext
            override fun resumeWith(res: Result<JsonValue>) {
                outcome.result = res
            }
        })
        runMain()
        return outcome
    }

    @Test
    fun emitsAnEventAfterTheHandshake() {
        val sent = connect()
        core.emit("app.tick", JsonString("tick"))
        assertEquals(listOf("""{"event":"app.tick","data":"tick"}"""), sent)
    }

    @Test
    fun distinguishesAbsentDataFromNullData() {
        val sent = connect()
        core.emit("app.a") // no data member
        core.emit("app.b", JsonNull) // an explicit null
        assertEquals(listOf("""{"event":"app.a"}""", """{"event":"app.b","data":null}"""), sent)
    }

    @Test
    fun keepsEventPayloadsUnchanged() {
        val sent = connect()
        val data = JsonObject("quote" to JsonString("\"\\\n"), "text" to JsonString("日本語 😀"))
        core.emit("app.data", data)
        // The data member reads back as the value that went in.
        val dataText = sent.single().substringAfter("\"data\":").dropLast(1)
        assertEquals(data.toJsonText(), JsonParser.parse(dataText).toJsonText())
    }

    @Test
    fun queuesEventsUntilTheHandshakeCompletes() {
        core.emit("app.tick", JsonNumber.of(1)) // before any page: queued
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""")
        val sent = page.sent
        // Once the page has answered the ping that follows the hello result, in order.
        assertEquals(
            listOf(
                """{"id":"js-1","result":{"version":1}}""",
                READY,
                """{"event":"app.tick","data":1}""",
            ),
            sent,
        )
    }

    @Test
    fun rejectsInvalidAndReservedEventNames() {
        assertThrows(IllegalArgumentException::class.java) { core.emit("invalid") }
        assertThrows(IllegalArgumentException::class.java) { core.emit("slimbridge.ready") }
    }

    @Test
    fun refusesOversizedEvents() {
        connect()
        val big = JsonString("x".repeat(ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE))
        assertThrows(BridgeError::class.java) { core.emit("app.big", big) }
        assertEquals(listOf(Diagnostic.Kind.EVENT_TOO_LARGE), kinds())
    }

    @Test
    fun returnsTheCallResult() {
        val sent = connect()
        val call = startCall("page.echo", JsonObject("text" to JsonString("hi")))
        assertEquals("""{"id":"native-1","method":"page.echo","params":{"text":"hi"}}""", sent.single())
        assertNull(call.result) // waiting for the page
        receive("""{"id":"native-1","result":"hi"}""")
        assertEquals(JsonString("hi"), call.result!!.getOrThrow())
    }

    @Test
    fun settlesWithThePagesErrorObject() {
        connect()
        val call = startCall("page.fail")
        receive("""{"id":"native-1","error":{"code":1001,"message":"Denied","data":{"why":"camera"}}}""")
        val error = call.result!!.exceptionOrNull() as BridgeError
        assertEquals(1001, error.code)
        assertEquals("Denied", error.message)
        assertEquals("""{"why":"camera"}""", error.data?.toJsonText())
    }

    @Test
    fun matchesResponsesOnlyToOutstandingCalls() {
        connect()
        val call = startCall("page.echo")
        // A response that matches no outstanding call is dropped and reported.
        receive("""{"id":"native-99","result":1}""")
        assertEquals(listOf(Diagnostic.Kind.UNKNOWN_RESPONSE), kinds())
        assertNull(call.result)
        receive("""{"id":"native-1","result":"ok"}""")
        assertEquals(JsonString("ok"), call.result!!.getOrThrow())
    }

    @Test
    fun timesOutTheCall() {
        connect()
        val call = startCall("page.slow")
        assertNull(call.result)
        timer.fireAll() // the timeout ends
        val error = call.result!!.exceptionOrNull() as BridgeError
        assertEquals(ErrorCode.TIMEOUT, error.code)
    }

    @Test
    fun zeroTimeoutDisablesIt() {
        connect()
        val call = startCall("page.slow", timeout = Duration.ZERO)
        timer.fireAll() // nothing was scheduled
        assertEquals(0, timer.tasks.size)
        assertNull(call.result) // still waiting
        receive("""{"id":"native-1","result":"ok"}""")
        assertEquals(JsonString("ok"), call.result!!.getOrThrow())
    }

    @Test
    fun queuesCallsUntilTheHandshakeCompletes() {
        val call = startCall("page.echo") // before any page: queued
        assertNull(call.result)
        val page = Page()
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", page)
        // Once the page has answered the ping that follows the hello result, in order.
        assertEquals(
            listOf(
                """{"id":"js-1","result":{"version":1}}""",
                READY,
                """{"id":"native-1","method":"page.echo"}""",
            ),
            page.sent,
        )
        receive("""{"id":"native-1","result":"ok"}""", page)
        assertEquals(JsonString("ok"), call.result!!.getOrThrow())
    }

    // The data string that makes an event's JSON text exactly `bytes` long:
    // {"event":"<name>","data":"<n a's>"} is 22 + name.length + n bytes.
    private fun paddedData(name: String, bytes: Int): JsonString = JsonString("a".repeat(bytes - 22 - name.length))

    @Test
    fun queueBoundDropsAnEventThatDoesNotFit() {
        core.queueSizeLimit = 100
        core.emit("app.first", paddedData("app.first", 100)) // exactly 100 bytes: fits an empty queue
        assertEquals(100L, core.queuedByteCount)
        core.emit("app.over", JsonString("a")) // 22 + 8 + 1 = 31 bytes: 100 + 31 > 100, dropped
        assertEquals(100L, core.queuedByteCount)
        assertEquals(listOf(Diagnostic.Kind.EVENT_DROPPED), kinds())
        // The event that fit is still sent at the flush; the dropped one never is.
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""")
        val sent = page.sent
        assertEquals(0L, core.queuedByteCount)
        assertTrue(sent.any { it.startsWith("""{"event":"app.first"""") })
        assertTrue(sent.none { it.startsWith("""{"event":"app.over"""") })
    }

    @Test
    fun queueBoundRejectsACallThatDoesNotFit() {
        core.queueSizeLimit = 100
        core.emit("app.filler", paddedData("app.filler", 100)) // the queue now holds exactly the bound
        assertEquals(100L, core.queuedByteCount)
        val call = startCall("page.echo") // does not fit: rejects with -32004, never queued
        val error = call.result!!.exceptionOrNull() as BridgeError
        assertEquals(ErrorCode.NOT_CONNECTED, error.code)
        assertEquals(100L, core.queuedByteCount)
    }

    @Test
    fun queueBoundTotalGoesDownOnFlush() {
        core.queueSizeLimit = 200
        core.emit("app.a", paddedData("app.a", 100))
        core.emit("app.b", paddedData("app.b", 100))
        assertEquals(200L, core.queuedByteCount)
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""")
        val sent = page.sent
        assertEquals(0L, core.queuedByteCount)
        assertTrue(sent.any { it.startsWith("""{"event":"app.a"""") })
        assertTrue(sent.any { it.startsWith("""{"event":"app.b"""") })
    }

    @Test
    fun queueBoundTotalGoesDownOnTimeout() {
        core.queueSizeLimit = 200
        val call = startCall("page.echo", timeout = Duration.ofMillis(50))
        assertNull(call.result) // queued, waiting for the page
        assertTrue(core.queuedByteCount > 0)
        timer.fireAll() // the timeout ends the call
        val error = call.result!!.exceptionOrNull() as BridgeError
        assertEquals(ErrorCode.TIMEOUT, error.code)
        assertEquals(0L, core.queuedByteCount)
    }

    @Test
    fun queueBoundTotalGoesDownWhenThePageGoesAway() {
        core.queueSizeLimit = 200
        core.emit("app.a", paddedData("app.a", 100)) // queued: no page yet
        assertEquals(100L, core.queuedByteCount)
        receive("""{"event":"page.changed"}""", Page()) // a page starts, no handshake; the event stays queued
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", Page()) // that page is gone
        assertEquals(0L, core.queuedByteCount)
        assertTrue(kinds().contains(Diagnostic.Kind.EVENT_DROPPED))
    }

    @Test
    fun queueBoundIsTheLargerOf16MiBAndMaxMessageSize() {
        // With the default 1 MiB limit, the bound is 16 MiB.
        assertEquals(16L * 1024 * 1024, core.queueSizeLimit)
        // With a larger limit, the bound is the limit, so a message over 16 MiB
        // but within maxMessageSize is queued, not dropped: a fixed 16 MiB bound
        // would refuse it.
        val maxMessageSize = 17 * 1024 * 1024
        val localDiagnostics = mutableListOf<Diagnostic>()
        val localCore = BridgeCore(
            maxMessageSize = maxMessageSize,
            onDiagnostic = { localDiagnostics.add(it) },
            mainExecutor = { },
            callTimer = noTimer,
        )
        assertEquals(maxMessageSize.toLong(), localCore.queueSizeLimit)
        val bytes = 16 * 1024 * 1024 + 1024
        localCore.emit("app.big", JsonString("a".repeat(bytes - 22 - "app.big".length)))
        assertEquals(bytes.toLong(), localCore.queuedByteCount)
        assertTrue(localDiagnostics.isEmpty())
    }

    @Test
    fun queueOverflowReportDoesNotReenter() {
        val localDiagnostics = mutableListOf<Diagnostic>()
        var reports = 0
        var hookEnabled = true
        lateinit var localCore: BridgeCore
        localCore = BridgeCore(
            maxMessageSize = ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE,
            onDiagnostic = {
                localDiagnostics.add(it)
                // Forward the diagnostic to the page as an event, as a diagnostics
                // panel does: the forwarded event meets the same full queue. Without
                // the guard its drop is reported too and the hook reenters without
                // end. The counter bounds the reentry so a regression fails the test.
                reports += 1
                if (hookEnabled && reports <= 10) localCore.emit("diagnostics.reported", JsonString("a"))
            },
            mainExecutor = { },
            callTimer = noTimer,
        )
        localCore.queueSizeLimit = 100
        localCore.emit("app.first", paddedData("app.first", 100)) // the queue now holds exactly the bound
        assertEquals(100L, localCore.queuedByteCount)
        localCore.emit("app.over", JsonString("a")) // does not fit: dropped and reported once
        assertEquals(1, reports)
        assertEquals(listOf(Diagnostic.Kind.EVENT_DROPPED), localDiagnostics.map { it.kind })
        assertEquals(100L, localCore.queuedByteCount)
        // The guard ends with the report: a later overflow is reported again.
        hookEnabled = false
        localCore.emit("app.over2", JsonString("a"))
        assertEquals(2, reports)
        assertEquals(2, localDiagnostics.size)
        assertEquals(100L, localCore.queuedByteCount)
    }

    @Test
    fun numbersCallRequestIdsPerPage() {
        val sentA = connect()
        startCall("page.a1")
        startCall("page.a2")
        assertEquals(
            listOf("""{"id":"native-1","method":"page.a1"}""", """{"id":"native-2","method":"page.a2"}"""),
            sentA,
        )
        // A new page starts the counter over (spec section 7).
        val sentB = connect(Page())
        startCall("page.b1")
        assertEquals(listOf("""{"id":"native-1","method":"page.b1"}"""), sentB)
    }

    @Test
    fun settlesOutstandingCallsWhenThePageGoesAway() {
        connect()
        val call = startCall("page.slow")
        assertNull(call.result)
        // A new main-frame page means the previous one is gone.
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", Page())
        val error = call.result!!.exceptionOrNull() as BridgeError
        assertEquals(ErrorCode.NOT_CONNECTED, error.code)
    }

    @Test
    fun dropsQueuedEventsWhenThePageGoesAway() {
        core.emit("app.tick", JsonNumber.of(1)) // queued: no page yet
        receive("""{"event":"page.changed"}""", Page()) // a page starts, no handshake; the event stays queued
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", Page()) // that page is gone
        assertTrue(kinds().contains(Diagnostic.Kind.EVENT_DROPPED))
    }

    @Test
    fun pageStartedSettlesOutstandingCallsAndDropsQueuedEvents() {
        // The host reports the first page's start: no page has posted, so the
        // first call settles nothing.
        core.pageStarted(TEST_PAGE_URL)
        // A page seen (its first main-frame message), the handshake not
        // complete: the call and the event wait in its queue.
        receive("""{"id":"js-1","method":"device.getInfo"}""")
        core.emit("app.tick", JsonNumber.of(1)) // queued
        val call = startCall("page.echo") // queued
        assertNull(call.result)
        // The host reports the next page's start: the old page is gone.
        core.pageStarted(TEST_PAGE_URL)
        val error = call.result!!.exceptionOrNull() as BridgeError
        assertEquals(ErrorCode.NOT_CONNECTED, error.code)
        assertTrue(kinds().contains(Diagnostic.Kind.EVENT_DROPPED))
    }

    @Test
    fun pageStartedGivesTheNextPageAFreshHandshake() {
        core.pageStarted(TEST_PAGE_URL) // the host reports the first page's start
        connect()
        val call = startCall("page.slow") // outstanding on the connected page
        core.pageStarted(TEST_PAGE_URL) // the host reports the next page's start: the page is gone
        val error = call.result!!.exceptionOrNull() as BridgeError
        assertEquals(ErrorCode.NOT_CONNECTED, error.code)
        // A page that starts after the hook runs its own handshake, and the
        // request counter starts over for it (spec section 7).
        val sentB = connect(Page())
        startCall("page.b1")
        assertEquals(listOf("""{"id":"native-1","method":"page.b1"}"""), sentB)
    }

    @Test
    fun pageStartedBeforeAnyPageKeepsTheWaitingQueue() {
        core.emit("app.tick", JsonNumber.of(1)) // queued: no page yet
        // The hook fires for the first page too: nothing is seen yet, so it
        // settles nothing and the queue still waits for the first page.
        core.pageStarted(TEST_PAGE_URL)
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""")
        val sent = page.sent
        assertEquals(
            listOf(
                """{"id":"js-1","result":{"version":1}}""",
                READY,
                """{"event":"app.tick","data":1}""",
            ),
            sent,
        )
    }

    @Test
    fun pageStartedIgnoresLateMessagesFromTheOldPage() {
        core.pageStarted(TEST_PAGE_URL) // the host reports the first page's start
        connect()
        core.pageStarted(TEST_PAGE_URL) // the host reports the next page's start: the page is gone
        // A call made after the hook waits in the placeholder for the next
        // page.
        val call = startCall("page.echo") // queued
        assertNull(call.result)
        // A message already in flight from the old page's channel arrives
        // late: it is ignored, so it answers nothing and does not bring the
        // retired state back as the current page.
        receive("""{"id":"js-9","method":"slimbridge.hello","params":{"versions":[1]}}""")
        assertTrue(page.sent.isEmpty())
        // The next page runs its own handshake, and the queued call goes out
        // once it is confirmed (spec section 13.6).
        val next = Page()
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", next)
        assertEquals(
            listOf(
                """{"id":"js-1","result":{"version":1}}""",
                READY,
                """{"id":"native-1","method":"page.echo"}""",
            ),
            next.sent,
        )
        // The page answers the call it received.
        receive("""{"id":"native-1","result":"ok"}""", next)
        assertEquals(JsonString("ok"), call.result!!.getOrThrow())
    }

    @Test
    fun pageStartedKeepsTheFirstPageThatPostedBeforeItsHook() {
        // The platform does not document the order between a page's first
        // message and the host's onPageStarted: the shim's hello can reach the
        // core before the hook fires. The first page is the page the hook is
        // about, so the first call retires nothing (the issue's repro).
        val first = Page()
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", first)
        assertEquals(listOf("""{"id":"js-1","result":{"version":1}}""", READY), first.sent)
        first.sent.clear()
        // The host reports the page's start after its first message: nothing
        // is retired, and nothing is sent or dropped for the page.
        core.pageStarted(TEST_PAGE_URL)
        assertTrue(first.sent.isEmpty())
        // The page keeps its channel: its messages are still answered, and the
        // app's calls and events reach it.
        receive("""{"id":"js-2","method":"slimbridge.hello","params":{"versions":[1]}}""", first)
        assertEquals(listOf("""{"id":"js-2","result":{"version":1}}"""), first.sent)
        first.sent.clear()
        val call = startCall("page.echo")
        assertEquals(listOf("""{"id":"native-1","method":"page.echo"}"""), first.sent)
        receive("""{"id":"native-1","result":"ok"}""", first)
        assertEquals(JsonString("ok"), call.result!!.getOrThrow())
        core.emit("app.tick", JsonNumber.of(1))
        assertEquals(listOf("""{"id":"native-1","method":"page.echo"}""", """{"event":"app.tick","data":1}"""), first.sent)
    }

    @Test
    fun pageStartedKeepsAPageThatPostedAfterTheLastHook() {
        core.pageStarted(TEST_PAGE_URL) // the host reports the first page's start
        val first = Page()
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", first)
        // The next page posts before the host reports its start: it becomes
        // the current page, and the first page is gone by the successor's
        // first message.
        val second = Page()
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", second)
        assertEquals(listOf("""{"id":"js-1","result":{"version":1}}""", READY), second.sent)
        second.sent.clear()
        // The host reports the second page's start after its first message:
        // two pages posted since the previous call, and the newest is the page
        // the hook is about, so nothing is retired.
        core.pageStarted(TEST_PAGE_URL)
        assertTrue(second.sent.isEmpty())
        // The page keeps its channel, and the app's calls and events reach it.
        val call = startCall("page.echo")
        assertEquals(listOf("""{"id":"native-1","method":"page.echo"}"""), second.sent)
        receive("""{"id":"native-1","result":"ok"}""", second)
        assertEquals(JsonString("ok"), call.result!!.getOrThrow())
        core.emit("app.tick", JsonNumber.of(1))
        assertEquals(listOf("""{"id":"native-1","method":"page.echo"}""", """{"event":"app.tick","data":1}"""), second.sent)
    }

    @Test
    fun pageStartedStillRetiresAfterARacedHook() {
        core.pageStarted(TEST_PAGE_URL) // the host reports the first page's start
        val first = Page()
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", first)
        val second = Page()
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", second)
        core.pageStarted(TEST_PAGE_URL) // the raced hook: retires nothing, the second page stays
        val call = startCall("page.echo") // outstanding on the second page
        assertNull(call.result)
        // The next navigation's hook: no page posted since the raced call, so
        // the second page is the previous page and is retired.
        core.pageStarted(TEST_PAGE_URL)
        val error = call.result!!.exceptionOrNull() as BridgeError
        assertEquals(ErrorCode.NOT_CONNECTED, error.code)
    }

    @Test
    fun pageStartedKeepsTheRacedPageAfterAPageOutsideTheOriginRules() {
        // The host calls the hook for every load. The page outside the origin
        // rules gets neither the shim nor the channel: it never posts. The
        // next page (inside the rules) posts its hello before its own hook
        // fires. At that hook the core cannot tell the posted page from one
        // that posted after the previous hook - but the previous hook
        // announced a page that cannot post at all, so the posted page is the
        // page this hook announces, and the hook keeps it: its calls complete
        // instead of being retired (issue #243).
        core.pageStarted(OTHER_PAGE_URL) // the hook for the page outside the rules
        val raced = Page()
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", raced)
        assertEquals(listOf("""{"id":"js-1","result":{"version":1}}""", READY), raced.sent)
        raced.sent.clear()
        core.pageStarted(TEST_PAGE_URL) // the raced page's hook: it stays
        assertTrue(raced.sent.isEmpty())
        // The page keeps its channel: the app's call completes on it.
        val call = startCall("page.echo")
        assertEquals(listOf("""{"id":"native-1","method":"page.echo"}"""), raced.sent)
        receive("""{"id":"native-1","result":"ok"}""", raced)
        assertEquals(JsonString("ok"), call.result!!.getOrThrow())
    }

    @Test
    fun pageStartedSettlesOutstandingCallsOfAPageInsideTheRulesWithUserInfo() {
        // A page inside the rules whose URL carries user info has the origin
        // without it (the URL Standard), so the hook admits it like any page
        // inside the rules: the next hook, before the successor posts, retires
        // it in the normal order, and its outstanding calls settle with
        // -32004 instead of waiting for their timeout.
        core.pageStarted(USER_INFO_PAGE_URL) // the hook for the page with user info
        val first = Page()
        receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", first)
        assertEquals(listOf("""{"id":"js-1","result":{"version":1}}""", READY), first.sent)
        first.sent.clear()
        val call = startCall("page.echo") // outstanding on the page
        assertNull(call.result)
        // The successor's hook: the previous page posted since the previous
        // call and announced a page inside the rules, so it is retired.
        core.pageStarted(TEST_PAGE_URL)
        val error = call.result!!.exceptionOrNull() as BridgeError
        assertEquals(ErrorCode.NOT_CONNECTED, error.code)
    }

    @Test
    fun stopsServingAfterDetach() {
        connect()
        core.detach()
        core.emit("app.tick") // dropped silently, no exception
        val call = startCall("page.echo")
        val error = call.result!!.exceptionOrNull() as BridgeError
        assertEquals(ErrorCode.NOT_CONNECTED, error.code)
    }

    @Test
    fun rejectsInvalidCallArguments() {
        assertTrue(startCall("invalid").result!!.exceptionOrNull() is IllegalArgumentException)
        assertTrue(startCall("slimbridge.hello").result!!.exceptionOrNull() is IllegalArgumentException)
        assertTrue(startCall("page.echo", null, Duration.ofSeconds(-1)).result!!.exceptionOrNull() is IllegalArgumentException)
    }

    // --- the delivery allowlist (spec section 12.1) ---

    private val otherOrigins = AllowedOrigins.Origins(setOf("https://other.example"))

    private fun assertRefused(call: CallOutcome) {
        val error = call.result!!.exceptionOrNull() as BridgeError
        assertEquals(ErrorCode.NOT_CONNECTED, error.code)
        assertEquals("Not connected: the page's origin is not allowed for delivery", error.message)
    }

    /** Sends the hello of [page] from [origin] (`null` is opaque) and returns what was sent after its result. */
    private fun connectFrom(origin: String?, page: Page = this.page): List<String> {
        core.receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", true, origin, page, page.reply)
        runMain()
        answerPings(page, origin = origin)
        assertEquals("""{"id":"js-1","result":{"version":1}}""", page.sent.first())
        return page.sent.drop(1)
    }

    @Test
    fun deliveryIsClosedByDefault() {
        val closed = BridgeCore(ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE, { diagnostics.add(it) }, { it.run() }, noTimer)
        allowTestOrigin(closed, "math")
        closed.register("math.one") { JsonNumber.of(1) }
        closed.emit("app.queued")
        closed.receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", true, TEST_ORIGIN, page, page.reply)
        answerPings(core = closed)
        closed.emit("app.tick")
        // The handshake, the ready signal, and responses are not restricted.
        closed.receive("""{"id":"js-2","method":"math.one"}""", true, TEST_ORIGIN, page, page.reply)
        assertEquals(
            listOf("""{"id":"js-1","result":{"version":1}}""", READY, """{"id":"js-2","result":1}"""),
            page.sent,
        )
        assertEquals(List(2) { Diagnostic.Kind.DELIVERY_ORIGIN_NOT_ALLOWED }, kinds())
        assertFalse(closed.removeDeliveryAllowedOrigins())
    }

    @Test
    fun refusesDeliveryToAnOriginThatIsNotAllowed() {
        core.setDeliveryAllowedOrigins(otherOrigins)
        val sent = connect()
        core.emit("app.tick")
        val call = startCall("page.echo")
        assertRefused(call)
        assertEquals(emptyList<String>(), sent)
        assertTrue("a refused call starts no timeout", timer.tasks.isEmpty())
        assertEquals(
            listOf(
                "Did not deliver the event app.tick to the page: its origin ($TEST_ORIGIN) is not allowed for delivery",
                "Did not deliver the request native-1 (page.echo) to the page: its origin ($TEST_ORIGIN) is not allowed for delivery",
            ),
            diagnostics.map { it.message },
        )
        assertEquals(List(2) { Diagnostic.Kind.DELIVERY_ORIGIN_NOT_ALLOWED }, kinds())
    }

    @Test
    fun aDeliveryAllowlistChangeAppliesToTheNextMessage() {
        val sent = connect()
        core.emit("app.a")
        core.setDeliveryAllowedOrigins(otherOrigins)
        core.emit("app.b")
        core.setDeliveryAllowedOrigins(AllowedOrigins.Origins(setOf(TEST_ORIGIN)))
        core.emit("app.c")
        assertEquals(listOf("""{"event":"app.a"}""", """{"event":"app.c"}"""), sent)
    }

    @Test
    fun removingTheDeliveryAllowlistClosesDelivery() {
        val sent = connect()
        // A call that is already with the page is still answered.
        val outstanding = startCall("page.echo")
        assertTrue(core.removeDeliveryAllowedOrigins())
        assertFalse(core.removeDeliveryAllowedOrigins())
        core.emit("app.tick")
        assertRefused(startCall("page.echo"))
        assertEquals(1, sent.size)
        receive("""{"id":"native-1","result":"ok"}""")
        assertEquals(JsonString("ok"), outstanding.result!!.getOrThrow())
    }

    @Test
    fun onlyAnyOriginDeliversToAnOpaqueOrigin() {
        connectFrom(null)
        page.sent.clear()
        core.emit("app.a")
        assertRefused(startCall("page.echo"))
        assertTrue(diagnostics.all { "(null)" in it.message })
        core.setDeliveryAllowedOrigins(AllowedOrigins.AnyOrigin)
        core.emit("app.b")
        assertEquals(listOf("""{"event":"app.b"}"""), page.sent)
    }

    @Test
    fun queuedMessagesAreCheckedWhenTheQueueIsFlushed() {
        // Queued while delivery is allowed, refused by the allowlist in force
        // when the page is confirmed.
        core.emit("app.tick")
        val call = startCall("page.echo")
        core.setDeliveryAllowedOrigins(otherOrigins)
        assertNull(call.result)
        assertEquals(listOf(READY), connectFrom(TEST_ORIGIN))
        assertRefused(call)
        assertTrue(timer.cleared())
        assertEquals(List(2) { Diagnostic.Kind.DELIVERY_ORIGIN_NOT_ALLOWED }, kinds())
    }

    @Test
    fun anAllowlistSetAfterQueuingCoversTheQueuedMessages() {
        core.removeDeliveryAllowedOrigins()
        core.emit("app.tick")
        startCall("page.echo")
        core.setDeliveryAllowedOrigins(AllowedOrigins.Origins(setOf(TEST_ORIGIN)))
        assertEquals(
            listOf(READY, """{"event":"app.tick"}""", """{"id":"native-1","method":"page.echo"}"""),
            connectFrom(TEST_ORIGIN),
        )
        assertEquals(emptyList<Diagnostic.Kind>(), kinds())
    }

    @Test
    fun deliveryFollowsTheOriginOfTheCurrentPage() {
        connect()
        val other = Page()
        connectFrom("https://other.example", other)
        other.sent.clear()
        core.emit("app.a")
        assertEquals(emptyList<String>(), other.sent)
        val back = Page()
        val sent = connect(back)
        core.emit("app.b")
        assertEquals(listOf("""{"event":"app.b"}"""), sent)
    }

    @Test
    fun anInvalidDeliveryOriginChangesNothing() {
        val sent = connect()
        val error = assertThrows(BridgeRegistrationException::class.java) {
            core.setDeliveryAllowedOrigins(AllowedOrigins.Origins(setOf("https://other.example", "https://*.example")))
        }
        assertEquals(BridgeRegistrationException.Reason.INVALID_ORIGIN, error.reason)
        core.emit("app.tick")
        assertEquals(listOf("""{"event":"app.tick"}"""), sent)
    }

    @Test
    fun aDiagnosticsHookThatSendsMessagesIsNotCalledAgainForThem() {
        var reports = 0
        lateinit var chatty: BridgeCore
        chatty = BridgeCore(
            ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE,
            { reports++; chatty.emit("app.diagnostic", JsonString(it.message)) },
            { it.run() },
            noTimer,
        )
        chatty.emit("app.queued")
        // Refused during the flush: the hook's own event joins the queue and
        // is refused without another report, so the flush ends.
        chatty.receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", true, TEST_ORIGIN, page, page.reply)
        answerPings(core = chatty)
        assertEquals(1, reports)
        // Refused when it is sent.
        chatty.emit("app.tick")
        assertEquals(2, reports)
        assertEquals(listOf("""{"id":"js-1","result":{"version":1}}""", READY), page.sent)
    }

    @Test
    fun aRefusedQueuedCallSettlesWhenTheDiagnosticsHookDetaches() {
        lateinit var detaching: BridgeCore
        detaching = BridgeCore(ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE, { detaching.detach() }, { it.run() }, noTimer)
        val results = mutableListOf<Result<JsonValue>>()
        repeat(2) {
            suspend { detaching.call("page.echo", null, null) }.startCoroutine(Continuation(EmptyCoroutineContext) { results.add(it) })
        }
        detaching.receive("""{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}""", true, TEST_ORIGIN, page, page.reply)
        answerPings(core = detaching)
        assertEquals(List(2) { ErrorCode.NOT_CONNECTED }, results.map { (it.exceptionOrNull() as BridgeError).code })
        assertEquals(listOf("""{"id":"js-1","result":{"version":1}}""", READY), page.sent)
    }

    private companion object {
        const val READY = """{"event":"slimbridge.ready"}"""

        /** The origin of the test page; [allowTestModules] allows it for the test modules. */
        const val TEST_ORIGIN = "https://app.example"

        /** The test page's URL: inside the channel origin rules, so its page can use the channel. */
        const val TEST_PAGE_URL = "$TEST_ORIGIN/index.html"

        /** A page URL outside the channel origin rules: its page gets no shim and never posts. */
        const val OTHER_PAGE_URL = "https://other.example/index.html"

        /** A test page URL with user info: inside the channel origin rules by its origin. */
        const val USER_INFO_PAGE_URL = "https://user:pass@app.example/index.html"
    }
}
