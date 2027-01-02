package net.projectflora.slimbridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.random.Random

/**
 * Fuzzes the inbound path with malformed messages (docs/threat-model.md,
 * "Fuzzing"): the spec's example messages, mutated by a seeded generator, so a
 * run is deterministic and a failure names the input that caused it.
 * `SLIMBRIDGE_FUZZ_ITERATIONS` sets the number of inputs of each test, and
 * `SLIMBRIDGE_FUZZ_SEED` the seed.
 */
class MessageFuzzTest {
    private val iterations = setting("SLIMBRIDGE_FUZZ_ITERATIONS", 20_000)
    private val seed = setting("SLIMBRIDGE_FUZZ_SEED", 57)

    private fun setting(name: String, fallback: Int): Int = System.getenv(name)?.toIntOrNull() ?: fallback

    /** The mutated texts of a corpus, the same for the same seed. */
    private class Inputs(seed: Int, private val corpus: List<String>, private val tokens: List<String>) {
        private val random = Random(seed)

        fun next(): String {
            var text = corpus.random(random)
            repeat(random.nextInt(4) + 1) {
                val start = random.nextInt(text.length + 1)
                val end = minOf(text.length, start + random.nextInt(12))
                text = when (random.nextInt(5)) {
                    0 -> text.removeRange(start, end)
                    1 -> text.substring(0, start) + tokens.random(random) + text.substring(start)
                    2 -> text.replaceRange(start, end, tokens.random(random))
                    3 -> text.substring(0, end) + text.substring(start)
                    else -> {
                        val other = corpus.random(random)
                        text.substring(0, start) + other.substring(random.nextInt(other.length + 1))
                    }
                }
            }
            return text
        }
    }

    private fun messages(seed: Int): Inputs {
        // The tests run in the module's directory.
        val examples = File("../../spec/examples")
        val corpus = listOf("valid", "invalid", "handshake/valid", "handshake/invalid").flatMap { folder ->
            val files = File(examples, folder).listFiles { file -> file.extension == "json" }.orEmpty()
            assertTrue(folder, files.isNotEmpty())
            files.sorted().map { it.readText().trim() }
        }
        return Inputs(seed, corpus + HANDLED_REQUESTS, TOKENS)
    }

    /** The input, for a failure message. */
    private fun where(index: Int, text: String) = "input $index: ${JsonWriter.quoted(text)}"

    /** The members written in the valid JSON [text]: its colons outside strings. */
    private fun countWrittenMembers(text: String): Int {
        var count = 0
        var inString = false
        var index = 0
        while (index < text.length) {
            when (text[index]) {
                '\\' -> if (inString) index++
                '"' -> inString = !inString
                ':' -> if (!inString) count++
            }
            index++
        }
        return count
    }

    private fun countMembers(value: JsonValue): Int = when (value) {
        is JsonObject -> value.size + value.values.sumOf { countMembers(it) }
        is JsonArray -> value.sumOf { countMembers(it) }
        else -> 0
    }

    @Test
    fun theParserKeepsEveryMemberOrRefusesTheText() {
        val inputs = messages(seed)
        var accepted = 0
        val refused = mutableSetOf<JsonParseException.Reason>()
        repeat(iterations) { index ->
            val text = inputs.next()
            // Any other exception fails the test.
            val value = try {
                JsonParser.parse(text)
            } catch (error: JsonParseException) {
                refused.add(error.reason)
                return@repeat
            }
            accepted++
            assertEquals(where(index, text), countWrittenMembers(text), countMembers(value))
            assertEquals(where(index, text), value, JsonParser.parse(value.toString()))
        }
        // The inputs reach every outcome.
        assertTrue(accepted > 0)
        assertEquals(JsonParseException.Reason.entries.toSet(), refused)
    }

    @Test
    fun theCoreSurvivesMalformedMessagesAndAnswersOnlyRequests() {
        val inputs = messages(seed + 1)
        val sent = mutableListOf<String>()
        var echoed = 0
        var failed = 0
        val core = BridgeCore(
            maxMessageSize = ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE,
            onDiagnostic = null,
            mainExecutor = { it.run() },
            callTimer = { _, _ -> ScheduledCall { } },
        )
        core.setAllowedOrigins("device", AllowedOrigins.Origins(setOf(ALLOWED)))
        core.register("device.echo") { params ->
            echoed++
            params
        }
        core.register("device.fail") {
            failed++
            error("secret detail")
        }
        val page = Any()
        val frame = Any()
        fun receive(text: String, origin: String, isMainFrame: Boolean = true) {
            sent.clear()
            core.receive(text, isMainFrame, origin, if (isMainFrame) page else frame) {
                // Every hello result is followed by a ping (spec section 13.4).
                if (!it.startsWith("{\"id\":\"native-ping-")) sent.add(it)
            }
        }
        receive("""{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}""", ALLOWED)
        assertEquals(2, sent.size)

        repeat(iterations) { index ->
            val text = inputs.next()
            val where = where(index, text)

            // Neither an origin that is not allowed nor a subframe reaches a handler.
            val before = echoed + failed
            receive(text, "https://other.example")
            checkAnswers(text, sent, where)
            receive(text, ALLOWED, isMainFrame = false)
            checkAnswers(text, sent, where)
            assertEquals(where, before, echoed + failed)

            receive(text, ALLOWED)
            checkAnswers(text, sent, where)
        }
        // The inputs reach both handlers, so the check above means something.
        assertTrue(echoed > 0)
        assertTrue(failed > 0)

        receive("""{"id":"probe","method":"device.echo","params":{"alive":true}}""", ALLOWED)
        assertEquals(listOf("""{"id":"probe","result":{"alive":true}}"""), sent)
    }

    /** At most one answer, to a request, with its ID, and without a handler's exception text. */
    private fun checkAnswers(text: String, sent: List<String>, where: String) {
        assertTrue(where, sent.size <= 1)
        val answerText = sent.firstOrNull() ?: return
        assertFalse(where, "secret detail" in answerText)
        val answer = JsonParser.parse(answerText) as JsonObject
        assertTrue(where, ("result" in answer) != ("error" in answer))
        assertFalse(where, "method" in answer || "event" in answer)
        val request = JsonParser.parse(text) as JsonObject
        assertTrue(where, "method" in request)
        assertEquals(where, request["id"], answer["id"])
    }

    @Test
    fun anOriginIsReadTheSameWayFromItsOwnText() {
        val inputs = Inputs(seed + 2, ORIGINS, ORIGIN_TOKENS)
        val rules = ChannelOriginRules(setOf("https://app.example", "https://*.app.example", "app://"))
        var accepted = 0
        repeat(iterations) { index ->
            val text = inputs.next()
            rules.allows(text) // Never throws.
            val origin = WebOrigin.parse(text) ?: return@repeat
            accepted++
            assertEquals(where(index, text), origin, WebOrigin.parse(origin.describe()))
        }
        assertTrue(accepted > 0)
    }

    private companion object {
        const val ALLOWED = "https://app.example"

        /** Requests that reach a handler. */
        val HANDLED_REQUESTS = listOf(
            """{"id":"js-1","method":"device.echo","params":{"a":[1,{"b":"c"}],"d":null}}""",
            """{"id":"js-2","method":"device.fail"}""",
        )

        /** Texts that parsers and validators commonly get wrong. */
        val TOKENS = listOf(
            "{", "}", "[", "]", ":", ",", "\"", "\\", "\\u", "\\ud800", "\\udc00", "\\u0000", "\u0000", "\n", "\u2028",
            "\ufeff", "\ud800", "\udc00", "😀", "null", "true", "false", "-", "-0", "01", "1.", "1e", "1e999999999",
            "1e-999999999", "9".repeat(400), "\"id\":\"js-1\",", "\"id\":1,", "\"method\":\"device.echo\",",
            "\"method\":\"slimbridge.hello\",", "\"method\":\"slimbridge.ready\",", "\"event\":\"slimbridge.ready\",",
            "\"event\":\"a.b\",", "\"params\":[],", "\"params\":{},", "\"result\":null,",
            "\"error\":{\"code\":1,\"message\":\"\"},", "\"versions\":[1]", "\"__proto__\":{},",
            "[".repeat(600), "{\"a\":".repeat(600),
        )

        /** Texts for the origin parser. */
        val ORIGINS = listOf(
            "https://app.example", "https://app.example:8443/", "http://127.0.0.1:80", "http://0x7f.1", "app://Local/",
            "https://[2001:db8::1]:443", "https://[::ffff:192.0.2.1]", "https://user:pass@app.example/a?b#c", "null",
            "data:text/html,a", "blob:https://app.example/1",
        )

        val ORIGIN_TOKENS = listOf(
            ":", "/", "//", "://", "@", "?", "#", "\\", "[", "]", ".", "..", "::", "%", "%00", "\u0000", " ", "0", "0x",
            "256", "65536", ":0", "*", "é", "\u3002", "\ud800", "https", "file",
        )
    }
}
