package net.projectflora.slimbridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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
    fun measuresUtf8Size() {
        assertEquals(1L, ProtocolRules.utf8Size("a"))
        assertEquals(2L, ProtocolRules.utf8Size("é"))
        assertEquals(3L, ProtocolRules.utf8Size("あ"))
        assertEquals(4L, ProtocolRules.utf8Size("😀"))
        assertEquals(3L, ProtocolRules.utf8Size("\uD800"))
        assertEquals(6L, ProtocolRules.utf8Size("\uDC00\uD800"))
    }
}
