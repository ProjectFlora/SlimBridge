//
// The parity tests of the annotation fixture (#55, plan approach 8): the
// actual generated handlers, registered on `BridgeCore` through the generated
// object's method→handler mapping (the same list `register` iterates), answer
// one shared request table identically to the hand-written equivalent and to
// the expected answers. The test drives the real mapping, not a
// re-derivation.
//
// The generated `register` delegates to the generated `install`, which takes
// the bridge's register/unregister as function values, so the real loop runs
// here against `BridgeCore` (the registration-rollback test below). The
// `Bridge`-typed wrappers and the `emit` helpers still need a `Bridge`, which
// needs the Android main looper and cannot run in a JVM test, so they stay
// pinned by the processor goldens and by the fixture compiling at all — the
// same split the Swift tests have. The events' wire shape (payload delivered,
// `data` omitted when payload-less) is asserted here at the core level, on
// the calls the generated `emit` helpers make.
//

package net.projectflora.slimbridge

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class AnnotatedModuleTest {
    private val mainQueue = ArrayDeque<Runnable>()

    private val core = BridgeCore(
        maxMessageSize = ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE,
        onDiagnostic = {},
        mainExecutor = { mainQueue.addLast(it) },
        callTimer = CallTimer { _, _ -> ScheduledCall { } },
    )

    /** One page: what the core sent to it. */
    private class Page {
        val sent = mutableListOf<String>()
        val reply = BridgeCore.Reply { sent.add(it) }
    }

    private val page = Page()

    @Before
    fun connect() {
        core.setAllowedOrigins(MODULE, AllowedOrigins.Origins(setOf(TEST_ORIGIN)))
        core.setDeliveryAllowedOrigins(AllowedOrigins.Origins(setOf(TEST_ORIGIN)))
        core.setChannelOriginRules(setOf(TEST_ORIGIN))
        receive(core, page, HELLO)
        assertEquals(listOf("""{"id":"js-1","result":{"version":1}}""", PING, READY), page.sent)
        receive(core, page, PING_ANSWER)
        page.sent.clear()
    }

    private fun receive(core: BridgeCore, page: Page, text: String) {
        core.receive(text, true, TEST_ORIGIN, page, page.reply)
        while (mainQueue.isNotEmpty()) mainQueue.removeFirst().run()
    }

    // -------------------------------------------------------- request table

    /** One request and the single answer every registration must give. */
    private class Entry(val request: String, val expected: String)

    private val table = listOf(
        Entry(
            """{"id":"1","method":"parity.greet","params":{"message":"hi","times":2}}""",
            """{"id":"1","result":"hihi"}""",
        ),
        Entry(
            """{"id":"2","method":"parity.greet","params":{"message":"hi"}}""",
            """{"id":"2","result":"hi"}""",
        ),
        Entry(
            """{"id":"3","method":"parity.greet","params":{"times":2}}""",
            invalid("3", "message"),
        ),
        Entry(
            """{"id":"4","method":"parity.greet","params":{"message":42,"times":2}}""",
            invalid("4", "message"),
        ),
        Entry(
            """{"id":"5","method":"parity.voidMethod"}""",
            """{"id":"5","result":null}""",
        ),
        Entry(
            """{"id":"6","method":"parity.noArgs","params":{"ignored":1}}""",
            """{"id":"6","result":42}""",
        ),
        Entry(
            """{"id":"7","method":"parity.failing","params":{"message":"x"}}""",
            """{"id":"7","error":{"code":42,"message":"App failure","data":{"detail":"x"}}}""",
        ),
        Entry(
            """{"id":"8","method":"parity.greet","params":{"message":null}}""",
            invalid("8", "message"),
        ),
        // The wire name differs from the declaration name: parity.sum calls add.
        Entry(
            """{"id":"9","method":"parity.sum","params":{"count":5,"total":9007199254740991}}""",
            """{"id":"9","result":"5/9007199254740991"}""",
        ),
        // An Int member rejects a value over its range (2^31), with the path.
        Entry(
            """{"id":"10","method":"parity.sum","params":{"count":2147483648,"total":1}}""",
            invalid("10", "count"),
        ),
        // A Long member keeps a value in its range, and a small one decodes
        // as the declared Long (not as the Int a generic cast would erase to).
        Entry(
            """{"id":"11","method":"parity.sum","params":{"count":7,"total":42}}""",
            """{"id":"11","result":"7/42"}""",
        ),
        Entry(
            """{"id":"12","method":"parity.echo","params":{"value":1.5}}""",
            """{"id":"12","result":1.5}""",
        ),
        // A Double member rejects a value too large for a finite Double
        // (1e999 overflows toDouble to infinity) before the method runs.
        Entry(
            """{"id":"13","method":"parity.echo","params":{"value":1e999}}""",
            invalid("13", "value"),
        ),
        // Section 6 defines integrality by the binary64 value, not the
        // spelling: the rounding input denotes the integer 1, and 2.0 the
        // integer 2 (method-definitions.md section 6).
        Entry(
            """{"id":"14","method":"parity.sum","params":{"count":1.00000000000000001,"total":2.0}}""",
            """{"id":"14","result":"1/2"}""",
        ),
        // A fraction no rounding clears is -32602, with the member path.
        Entry(
            """{"id":"15","method":"parity.sum","params":{"count":1.5,"total":1}}""",
            invalid("15", "count"),
        ),
        // The integer enum decodes through the same conversion: the rounding
        // input is entry 1.
        Entry(
            """{"id":"16","method":"parity.rate","params":{"level":1.00000000000000001}}""",
            """{"id":"16","result":"LOW"}""",
        ),
        Entry(
            """{"id":"17","method":"parity.rate","params":{"level":1.5}}""",
            invalid("17", "level"),
        ),
        // An integer the enum does not declare is -32602.
        Entry(
            """{"id":"18","method":"parity.rate","params":{"level":3}}""",
            invalid("18", "level"),
        ),
        // The factory collision (Orca Bot, 6524028098): the omitted member
        // takes the constructor's declared default — not the value of the
        // same-named top-level function Labeled shares its name with.
        Entry(
            """{"id":"19","method":"parity.labeled","params":{}}""",
            """{"id":"19","result":"declared"}""",
        ),
        Entry(
            """{"id":"20","method":"parity.labeled","params":{"label":"given"}}""",
            """{"id":"20","result":"given"}""",
        ),
    )

    private fun invalid(id: String, path: String) =
        """{"id":"$id","error":{"code":-32602,"message":"Invalid params","data":{"path":"$path"}}}"""

    @Test
    fun generatedHandlersAnswerTheTableAsExpected() {
        val target = BridgeCore(
            ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE,
            {},
            { mainQueue.addLast(it) },
            CallTimer { _, _ -> ScheduledCall { } },
        )
        for ((name, handler) in ParityModuleSlimbridge.methods) target.register(name, handler)
        assertEquals(table.map { it.expected }, runTable(target, Page()))
    }

    @Test
    fun handWrittenHandlersAnswerTheTableAsExpected() {
        val target = freshCore()
        registerHandWritten(target)
        assertEquals(table.map { it.expected }, runTable(target, Page()))
    }

    @Test
    fun generatedAndHandWrittenAnswersAreIdentical() {
        val generated = freshCore()
        for ((name, handler) in ParityModuleSlimbridge.methods) generated.register(name, handler)
        val generatedAnswers = runTable(generated, Page())
        val handWritten = freshCore()
        registerHandWritten(handWritten)
        val handWrittenAnswers = runTable(handWritten, Page())
        assertEquals(generatedAnswers, handWrittenAnswers)
    }

    // --------------------------------------------------------------- events

    @Test
    fun eventsDeliverTheirPayloadAndOmitDataWhenPayloadLess() {
        // The calls the generated emit helpers make: emitGreeted emits the
        // encoded payload, emitPing omits the data member (their shapes are
        // pinned by the processor goldens; a Bridge cannot run in a JVM test).
        core.emit("parity.greeted", JsonString("hello"))
        core.emit("parity.ping")
        assertEquals(
            listOf("""{"event":"parity.greeted","data":"hello"}""", """{"event":"parity.ping"}"""),
            page.sent,
        )
    }

    // ------------------------------------------------------ registration rollback

    @Test
    fun failedRegistrationRollsBackWhatItInstalled() {
        // The Orca Bot scenario (review 6519591148): the caller has already
        // registered the module's second method (parity.voidMethod) by hand.
        // The generated loop installs parity.greet, then collides.
        core.register("parity.voidMethod") { JsonString("by hand") }
        val failure = assertThrows(BridgeRegistrationException::class.java) {
            ParityModuleSlimbridge.install(core::register, core::unregister)
        }
        assertEquals(BridgeRegistrationException.Reason.ALREADY_REGISTERED, failure.reason)
        assertEquals("parity.voidMethod", failure.name)

        // The failure leaves the caller's handler intact and rolls back the
        // handler it installed: the second method still answers by hand, the
        // first is not found.
        receive(core, page, """{"id":"1","method":"parity.voidMethod"}""")
        receive(core, page, """{"id":"2","method":"parity.greet","params":{"message":"hi","times":2}}""")
        assertEquals(
            listOf(
                """{"id":"1","result":"by hand"}""",
                """{"id":"2","error":{"code":-32601,"message":"Method not found: parity.greet"}}""",
            ),
            page.sent,
        )
        page.sent.clear()

        // After the caller clears the conflict, the retry succeeds and both
        // names answer through the generated handlers.
        assertTrue(core.unregister("parity.voidMethod"))
        ParityModuleSlimbridge.install(core::register, core::unregister)
        receive(core, page, """{"id":"3","method":"parity.greet","params":{"message":"hi","times":2}}""")
        receive(core, page, """{"id":"4","method":"parity.voidMethod"}""")
        assertEquals(
            listOf(
                """{"id":"3","result":"hihi"}""",
                """{"id":"4","result":null}""",
            ),
            page.sent,
        )
    }

    @Test
    fun failedRegistrationRollsBackWhenTheAppPackageShadowsRuntimeException() {
        // The Orca Bot scenario (review 6523473970, comment 5068228492): the
        // fixture package declares a RuntimeException class, and the generated
        // install shares the package. Its catch must name kotlin.RuntimeException:
        // the conflict's BridgeRegistrationException is a kotlin.RuntimeException
        // but not the app's class, so an unqualified catch would miss it and
        // leave the handler this call installed behind.
        core.register("parity.voidMethod") { JsonString("by hand") }
        val failure = assertThrows(BridgeRegistrationException::class.java) {
            ParityModuleSlimbridge.install(core::register, core::unregister)
        }
        assertEquals(BridgeRegistrationException.Reason.ALREADY_REGISTERED, failure.reason)

        // The conflict removed the handler the install got to before it: the
        // first method is not found, and the caller's handler is intact.
        receive(core, page, """{"id":"1","method":"parity.greet","params":{"message":"hi","times":2}}""")
        receive(core, page, """{"id":"2","method":"parity.voidMethod"}""")
        assertEquals(
            listOf(
                """{"id":"1","error":{"code":-32601,"message":"Method not found: parity.greet"}}""",
                """{"id":"2","result":"by hand"}""",
            ),
            page.sent,
        )
        page.sent.clear()

        // The retry after the conflict clears installs cleanly: a leaked
        // handler would make register refuse parity.greet.
        assertTrue(core.unregister("parity.voidMethod"))
        ParityModuleSlimbridge.install(core::register, core::unregister)
        receive(core, page, """{"id":"3","method":"parity.greet","params":{"message":"hi","times":2}}""")
        assertEquals(listOf("""{"id":"3","result":"hihi"}"""), page.sent)
    }

    // -------------------------------------------------- emitted definition file

    @Test
    fun theBuildEmitsTheModulesDefinitionFile() {
        val emitted = File("build/generated").walkTopDown()
            .filter { it.isFile && it.name == "$MODULE.json" && it.parentFile?.name == "slimbridge" }
            .toList()
        assertEquals("expected exactly one emitted $MODULE.json", 1, emitted.size)
        assertEquals(EXPECTED_DEFINITION, emitted.single().readText().trim())
    }

    private val EXPECTED_DEFINITION =
        """{"format":1,"module":"parity","methods":{""" +
            """"greet":{"params":{"${'$'}ref":"#/${'$'}defs/Greeting"},"result":{"type":"string"}},""" +
            """"voidMethod":{"result":{"type":"null"}},""" +
            """"noArgs":{"result":{"type":"integer"}},""" +
            """"failing":{"params":{"${'$'}ref":"#/${'$'}defs/Greeting"},"result":{"type":"string"}},""" +
            """"sum":{"params":{"${'$'}ref":"#/${'$'}defs/Numbers"},"result":{"type":"string"}},""" +
            """"echo":{"params":{"${'$'}ref":"#/${'$'}defs/Reading"},"result":{"type":"number"}},""" +
            """"rate":{"params":{"${'$'}ref":"#/${'$'}defs/Rating"},"result":{"type":"string"}},""" +
            """"labeled":{"params":{"${'$'}ref":"#/${'$'}defs/Labeled"},"result":{"type":"string"}}},""" +
            """"events":{"greeted":{"data":{"type":"string"}},"ping":{}},""" +
            """"${'$'}defs":{"Greeting":{"type":"object","properties":{"message":{"type":"string"},""" +
            """"times":{"type":"integer"}},"required":["message"]},""" +
            """"Labeled":{"type":"object","properties":{"label":{"type":"string"}}},""" +
            """"Numbers":{"type":"object","properties":{"count":{"type":"integer"},"total":{"type":"integer"}},"required":["count","total"]},""" +
            """"Quality":{"type":"integer","enum":[1,2]},""" +
            """"Rating":{"type":"object","properties":{"level":{"${'$'}ref":"#/${'$'}defs/Quality"}},"required":["level"]},""" +
            """"Reading":{"type":"object","properties":{"value":{"type":"number"}},"required":["value"]}}}"""

    // ------------------------------------------------------ hand-written side

    /**
     * The hand-written equivalent: the same safe-cast pattern the
     * `Bridge.register` docs show, answering -32602 with the member path, and
     * the same functions the generated handlers call.
     */
    private fun registerHandWritten(core: BridgeCore) {
        core.register("parity.greet") { params ->
            val message = (params["message"] as? JsonString)?.value ?: throw invalidParams("message")
            JsonString(ParityModule.greet(ParityModule.Greeting(message, decodeTimes(params))))
        }
        core.register("parity.voidMethod") {
            ParityModule.voidMethod()
            JsonNull
        }
        core.register("parity.noArgs") {
            JsonNumber.of(ParityModule.noArgs())
        }
        core.register("parity.failing") { params ->
            val message = (params["message"] as? JsonString)?.value ?: throw invalidParams("message")
            // The function throws before it answers; the call is here for the
            // same decode contract the generated handler has.
            JsonString(ParityModule.failing(ParityModule.Greeting(message, decodeTimes(params))))
        }
        core.register("parity.sum") { params ->
            val count = params["count"] as? JsonNumber ?: throw invalidParams("count")
            // The integer members decode through the binary64 contract of
            // method-definitions.md section 6 (the generated asInteger and
            // asLong do the same): finiteness, integrality, and the
            // destination range before narrowing.
            val countValue = count.toDouble()
            if (!countValue.isFinite() || countValue != Math.floor(countValue)
                || countValue < Int.MIN_VALUE.toDouble() || countValue > Int.MAX_VALUE.toDouble()
            ) throw invalidParams("count")
            val total = params["total"] as? JsonNumber ?: throw invalidParams("total")
            val totalValue = total.toDouble()
            if (!totalValue.isFinite() || totalValue != Math.floor(totalValue)
                || totalValue >= Long.MAX_VALUE.toDouble() || totalValue < Long.MIN_VALUE.toDouble()
            ) throw invalidParams("total")
            JsonString(ParityModule.add(ParityModule.Numbers(countValue.toInt(), totalValue.toLong())))
        }
        core.register("parity.echo") { params ->
            val number = params["value"] as? JsonNumber ?: throw invalidParams("value")
            val value = number.toDouble()
            if (!value.isFinite()) throw invalidParams("value")
            JsonNumber.of(ParityModule.echo(ParityModule.Reading(value)))
        }
        core.register("parity.rate") { params ->
            val level = params["level"] as? JsonNumber ?: throw invalidParams("level")
            // The integer enum takes the same conversion as an ordinary
            // integer member, then the declared values decide membership.
            val value = level.toDouble()
            if (!value.isFinite() || value != Math.floor(value)
                || value >= Long.MAX_VALUE.toDouble() || value < Long.MIN_VALUE.toDouble()
            ) throw invalidParams("level")
            val quality = when (value.toLong()) {
                1L -> ParityModule.Quality.LOW
                2L -> ParityModule.Quality.HIGH
                else -> throw invalidParams("level")
            }
            JsonString(ParityModule.rate(ParityModule.Rating(quality)))
        }
        core.register("parity.labeled") { params ->
            // The optional member: absent takes the constructor's declared
            // default — never the same-named package function's value (the
            // factory collision, Orca Bot 6524028098).
            val label = if (!params.containsKey("label")) "declared"
            else (params["label"] as? JsonString)?.value ?: throw invalidParams("label")
            JsonString(ParityModule.labeled(Labeled(label)))
        }
    }

    /** The optional `times` member: absent takes the constructor's default. */
    private fun decodeTimes(params: JsonObject): Int {
        if (!params.containsKey("times")) return 1
        val number = params["times"] as? JsonNumber ?: throw invalidParams("times")
        val value = number.toDouble()
        if (!value.isFinite() || value != Math.floor(value)
            || value < Int.MIN_VALUE.toDouble() || value > Int.MAX_VALUE.toDouble()
        ) throw invalidParams("times")
        return value.toInt()
    }

    private fun invalidParams(path: String): BridgeError =
        BridgeError(ErrorCode.INVALID_PARAMS, "Invalid params", JsonObject("path" to JsonString(path)))

    // ------------------------------------------------------------------ harness

    private fun freshCore(): BridgeCore = BridgeCore(
        ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE,
        {},
        { mainQueue.addLast(it) },
        CallTimer { _, _ -> ScheduledCall { } },
    )

    /** Connects [target], runs every table request, and returns its answers. */
    private fun runTable(target: BridgeCore, page: Page): List<String> {
        target.setAllowedOrigins(MODULE, AllowedOrigins.Origins(setOf(TEST_ORIGIN)))
        target.setChannelOriginRules(setOf(TEST_ORIGIN))
        receive(target, page, HELLO)
        page.sent.clear()
        for (entry in table) {
            receive(target, page, entry.request)
        }
        assertEquals("every request answered exactly once", table.size, page.sent.size)
        return page.sent.toList()
    }

    private companion object {
        const val MODULE = "parity"
        const val TEST_ORIGIN = "https://app.example"
        const val HELLO = """{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}"""
        const val READY = """{"event":"slimbridge.ready"}"""
        const val PING = """{"id":"native-ping-1","method":"slimbridge.ping"}"""
        const val PING_ANSWER = """{"id":"native-ping-1","error":{"code":-32601,"message":"Method not found"}}"""
    }
}