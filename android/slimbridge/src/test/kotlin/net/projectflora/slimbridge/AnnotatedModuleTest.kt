//
// The parity tests of the annotation fixture (#55, plan approach 8): the
// actual generated handlers, registered on `BridgeCore` through the generated
// object's method→handler mapping (the same list `register` iterates), answer
// one shared request table identically to the hand-written equivalent and to
// the expected answers. The test drives the real mapping, not a
// re-derivation.
//
// The generated `register`/`emit` wrappers (the loops calling
// `Bridge.register`/`Bridge.emit`) need a `Bridge`, which needs the Android
// main looper and cannot run in a JVM test, so they stay pinned by the
// processor goldens and by the fixture compiling at all — the same split the
// Swift tests have. The events' wire shape (payload delivered, `data` omitted
// when payload-less) is asserted here at the core level, on the calls the
// generated `emit` helpers make.
//

package net.projectflora.slimbridge

import java.io.File
import org.junit.Assert.assertEquals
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
        core.setChannelOriginRules(setOf(TEST_ORIGIN))
        receive(core, page, HELLO)
        assertEquals(listOf("""{"id":"js-1","result":{"version":1}}""", READY), page.sent)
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
            """"failing":{"params":{"${'$'}ref":"#/${'$'}defs/Greeting"},"result":{"type":"string"}}},""" +
            """"events":{"greeted":{"data":{"type":"string"}},"ping":{}},""" +
            """"${'$'}defs":{"Greeting":{"type":"object","properties":{"message":{"type":"string"},""" +
            """"times":{"type":"integer"}},"required":["message"]}}}"""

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
    }

    /** The optional `times` member: absent takes the constructor's default. */
    private fun decodeTimes(params: JsonObject): Int {
        if (!params.containsKey("times")) return 1
        val number = params["times"] as? JsonNumber ?: throw invalidParams("times")
        val long = number.toLongOrNull() ?: throw invalidParams("times")
        if (long < Int.MIN_VALUE || long > Int.MAX_VALUE) throw invalidParams("times")
        return long.toInt()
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
    }
}