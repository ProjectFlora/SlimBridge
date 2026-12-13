package net.projectflora.slimbridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ProtocolTest {
    @Test
    fun acceptsValidNames() {
        listOf("camera.takePhoto", "a.b", "a1.b2.c3", "device.getInfo", "x" + ".y".repeat(63)).forEach {
            assertTrue(it, ProtocolRules.isValidName(it))
        }
        assertTrue(ProtocolRules.isValidName("a." + "b".repeat(126)))
    }

    @Test
    fun rejectsInvalidNames() {
        listOf(
            "", "camera", "Camera.takePhoto", "camera.TakePhoto", "camera.take_photo", "camera..take", "camera.",
            ".camera", "camera.take photo", "camera.takePhoto\n", "1a.b", "a.b" + "c".repeat(126), "é.b",
        ).forEach {
            assertFalse(it, ProtocolRules.isValidName(it))
        }
    }

    @Test
    fun checksIds() {
        assertTrue(ProtocolRules.isValidId("js-1"))
        assertTrue(ProtocolRules.isValidId("!~"))
        assertTrue(ProtocolRules.isValidId("a".repeat(64)))
        assertFalse(ProtocolRules.isValidId(""))
        assertFalse(ProtocolRules.isValidId("a".repeat(65)))
        assertFalse(ProtocolRules.isValidId("js 1"))
        assertFalse(ProtocolRules.isValidId("js-1\n"))
        assertFalse(ProtocolRules.isValidId("é"))
    }

    @Test
    fun writesResponses() {
        assertEquals("""{"id":"js-1","result":null}""", ProtocolRules.successResponse("js-1", "null"))
        assertEquals(
            """{"id":"js-1","error":{"code":1001,"message":"Denied \"x\"","data":{"p":"camera"}}}""",
            ProtocolRules.errorResponse("js-1", BridgeError(1001, "Denied \"x\"", JsonObject("p" to JsonString("camera")))),
        )
        assertEquals(
            """{"id":"js-1","error":{"code":-32603,"message":"Internal error"}}""",
            ProtocolRules.errorResponse("js-1", BridgeError(ErrorCode.INTERNAL_ERROR, "Internal error")),
        )
        assertEquals("""{"event":"slimbridge.ready"}""", ProtocolRules.event("slimbridge.ready"))
    }

    @Test
    fun writesEventsAndRequests() {
        val limit = 4096L
        assertEquals("""{"event":"app.tick"}""", ProtocolRules.event("app.tick", null, limit))
        assertEquals("""{"event":"app.tick","data":null}""", ProtocolRules.event("app.tick", JsonNull, limit))
        assertEquals(
            """{"event":"app.tick","data":{"n":1,"ok":true}}""",
            ProtocolRules.event("app.tick", JsonObject("n" to JsonNumber.of(1), "ok" to JsonBool.TRUE), limit),
        )
        assertEquals("""{"id":"native-1","method":"page.getInfo"}""", ProtocolRules.request("native-1", "page.getInfo", null, limit))
        assertEquals(
            """{"id":"native-1","method":"page.getInfo","params":{}}""",
            ProtocolRules.request("native-1", "page.getInfo", JsonObject.EMPTY, limit),
        )
    }

    @Test
    fun keepsEventAndRequestPayloadsUnchanged() {
        // Quotes, newlines, non-ASCII text, and emoji pass through the text
        // unchanged, as JSON text with their escapes (the plan's acceptance
        // criteria for #36).
        val data = JsonObject(
            "quote" to JsonString("\" \\ \n"),
            "text" to JsonString("日本語 😀"),
            "lone" to JsonString("\uD800"),
        )
        val event = ProtocolRules.event("app.tick", data, 4096)!!
        val request = ProtocolRules.request("native-1", "page.echo", data, 4096)!!
        assertEquals(data, JsonParser.parse(event.substringAfter("\"data\":").dropLast(1)))
        assertEquals(data, JsonParser.parse(request.substringAfter("\"params\":").dropLast(1)))
    }

    @Test
    fun refusesEventsAndRequestsOverTheLimit() {
        val data = JsonString("a".repeat(64))
        val exact = ProtocolRules.event("app.tick", data, Long.MAX_VALUE)!!
        assertEquals(exact, ProtocolRules.event("app.tick", data, ProtocolRules.utf8Size(exact)))
        assertNull(ProtocolRules.event("app.tick", data, ProtocolRules.utf8Size(exact) - 1))
        val request = ProtocolRules.request("native-1", "page.echo", data, Long.MAX_VALUE)!!
        assertEquals(request, ProtocolRules.request("native-1", "page.echo", data, ProtocolRules.utf8Size(request)))
        assertNull(ProtocolRules.request("native-1", "page.echo", data, ProtocolRules.utf8Size(request) - 1))
    }

    @Test
    fun refusesEventsAndRequestsNestedTooDeep() {
        fun nested(levels: Int): JsonValue {
            var value: JsonValue = JsonNumber.of(1)
            repeat(levels) { value = JsonArray(listOf(value)) }
            return value
        }
        // The message's top-level object is one level, so the payload may
        // nest MAX_DEPTH - 1 levels (the same rule as a response, spec
        // section 10).
        assertEquals(
            true,
            ProtocolRules.event("app.tick", nested(JsonParser.MAX_DEPTH - 1), Long.MAX_VALUE)!!.contains("\"data\""),
        )
        assertNull(ProtocolRules.event("app.tick", nested(JsonParser.MAX_DEPTH), Long.MAX_VALUE))
        assertNull(ProtocolRules.request("native-1", "page.echo", nested(JsonParser.MAX_DEPTH), Long.MAX_VALUE))
    }

    @Test
    fun measuresUtf8Size() {
        assertEquals(1L, ProtocolRules.utf8Size("a"))
        assertEquals(2L, ProtocolRules.utf8Size("é"))
        assertEquals(3L, ProtocolRules.utf8Size("あ"))
        assertEquals(4L, ProtocolRules.utf8Size("😀"))
        assertEquals(3L, ProtocolRules.utf8Size("\uD800"))
        assertEquals(6L, ProtocolRules.utf8Size("\uDC00\uD800"))
    }
}
