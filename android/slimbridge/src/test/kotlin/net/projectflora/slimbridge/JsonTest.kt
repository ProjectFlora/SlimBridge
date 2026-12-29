package net.projectflora.slimbridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class JsonTest {
    private fun reason(text: String): JsonParseException.Reason =
        assertThrows(JsonParseException::class.java) { JsonValue.parse(text) }.reason

    private fun nested(levels: Int): String = "[".repeat(levels) + "]".repeat(levels)

    @Test
    fun parsesEveryKindOfValue() {
        val value = JsonValue.parse(""" { "a" : [ 1, -0.5e+3, true, false, null, "x" ], "b": {} } """)
        assertEquals(
            JsonObject(
                "a" to JsonArray(
                    JsonNumber("1"), JsonNumber("-0.5e+3"), JsonBool.TRUE, JsonBool.FALSE, JsonNull, JsonString("x"),
                ),
                "b" to JsonObject.EMPTY,
            ),
            value,
        )
    }

    @Test
    fun keepsNumberText() {
        assertEquals("0.80", (JsonValue.parse("0.80") as JsonNumber).text)
        assertEquals("12345678901234567890123", JsonValue.parse("12345678901234567890123").toJsonText())
    }

    @Test
    fun keepsMemberOrder() {
        val value = JsonValue.parse("""{"b":1,"a":2}""") as JsonObject
        assertEquals(listOf("b", "a"), value.keys.toList())
        assertEquals("""{"b":1,"a":2}""", value.toJsonText())
    }

    @Test
    fun decodesEscapes() {
        val value = JsonValue.parse(""""\"\\\/\b\f\n\r\t\u00e9\ud83d\ude00"""") as JsonString
        assertEquals("\"\\/\b\u000C\n\r\t\u00e9\uD83D\uDE00", value.value)
    }

    @Test
    fun keepsLoneSurrogates() {
        val value = JsonValue.parse(""""\ud800"""") as JsonString
        assertEquals("\uD800", value.value)
        assertEquals(""""\ud800"""", value.toJsonText())
    }

    @Test
    fun rejectsInvalidJson() {
        listOf(
            "", " ", "{", "[1,]", "{\"a\":1,}", "01", "1.", ".5", "+1", "1e", "-", "tru", "nul", "\"a",
            "\"\\x\"", "\"\\u12\"", "\"\u0001\"", "{a:1}", "[1 2]", "1 2", "'a'", "NaN", "Infinity",
            "\"\\u٠٠٠٠\"",
        ).forEach { text ->
            assertEquals(text, JsonParseException.Reason.SYNTAX, reason(text))
        }
    }

    @Test
    fun detectsDuplicateMembersAtAnyDepth() {
        assertEquals(JsonParseException.Reason.DUPLICATE_MEMBER, reason("""{"a":1,"a":2}"""))
        assertEquals(JsonParseException.Reason.DUPLICATE_MEMBER, reason("""{"x":[{"a":1,"\u0061":2}]}"""))
        // Different UTF-16 code units are different names, even when they look alike.
        JsonValue.parse("""{"\u00e9":1,"e\u0301":2}""")
        JsonValue.parse("""{"\ud800":1,"\ufffd":2}""")
    }

    @Test
    fun reportsInvalidJsonBeforeDuplicates() {
        assertEquals(JsonParseException.Reason.SYNTAX, reason("""{"a":1,"a":2"""))
    }

    @Test
    fun limitsNestingTo512Levels() {
        assertEquals(nested(512), JsonValue.parse(nested(512)).toJsonText())
        assertEquals(JsonParseException.Reason.TOO_DEEP, reason(nested(513)))
        // Stops at the limit, before the rest of the text is read.
        assertEquals(JsonParseException.Reason.TOO_DEEP, reason("[".repeat(513) + "oops"))
    }

    @Test
    fun writesStringsAsJsonStringifyDoes() {
        assertEquals(""""a\"\\\b\f\n\r\t\u0001\u001f/é😀"""", JsonString("a\"\\\b\u000C\n\r\t\u0001\u001f/é\uD83D\uDE00").toJsonText())
        assertEquals(""""\udc00x"""", JsonString("\uDC00x").toJsonText())
    }

    @Test
    fun writesDeeplyNestedValuesWithoutRecursion() {
        var value: JsonValue = JsonArray()
        repeat(100_000) { value = JsonArray(value) }
        assertEquals(200_002, value.toJsonText().length)
        assertEquals(JsonWriter.Outcome.TOO_DEEP, JsonWriter.write(value, StringBuilder(), 512, Long.MAX_VALUE))
        assertEquals(
            JsonWriter.Outcome.WRITTEN,
            JsonWriter.write(JsonValue.parse(nested(512)), StringBuilder(), 512, Long.MAX_VALUE),
        )
    }

    @Test
    fun stopsWritingAtTheByteLimit() {
        // Small in memory, about 10^30 bytes as text: one array shared at every level.
        var value: JsonValue = JsonString("x".repeat(100))
        repeat(30) { value = JsonArray(List(10) { _ -> value }) }
        val output = StringBuilder()
        assertEquals(JsonWriter.Outcome.TOO_LARGE, JsonWriter.write(value, output, 512, 1_048_576))
        assertTrue(output.length < 1_048_576 + 200)
        // Counted in UTF-8 bytes: "é" is 2.
        assertEquals(JsonWriter.Outcome.WRITTEN, JsonWriter.write(JsonString("éé"), StringBuilder(), 512, 6))
        assertEquals(JsonWriter.Outcome.TOO_LARGE, JsonWriter.write(JsonString("éé"), StringBuilder(), 512, 5))
    }

    @Test
    fun validatesNumberText() {
        listOf("0", "-0", "1", "10", "1.5", "1e5", "1E+5", "1e-5", "-0.0e0").forEach { JsonNumber(it) }
        listOf("", "01", "1.", ".1", "+1", "1e", "1e+", "--1", "0x1", "NaN", " 1").forEach { text ->
            assertThrows(text, IllegalArgumentException::class.java) { JsonNumber(text) }
        }
    }

    @Test
    fun convertsNumbers() {
        assertEquals(1, JsonNumber("1.0").toIntOrNull())
        assertEquals(1, JsonNumber("1e0").toIntOrNull())
        assertEquals(100, JsonNumber("1e2").toIntOrNull())
        assertNull(JsonNumber("1.5").toIntOrNull())
        assertNull(JsonNumber("2147483648").toIntOrNull())
        assertEquals(2147483648L, JsonNumber("2147483648").toLongOrNull())
        assertNull(JsonNumber("1e99999999999").toIntOrNull())
        assertEquals("3", JsonNumber.of(3.0).text)
        assertEquals("0", JsonNumber.of(-0.0).text)
        assertEquals("0.5", JsonNumber.of(0.5).text)
        assertThrows(IllegalArgumentException::class.java) { JsonNumber.of(Double.NaN) }
    }

    @Test
    fun comparesValues() {
        assertEquals(JsonObject("a" to JsonNumber.of(1), "b" to JsonNull), JsonObject("b" to JsonNull, "a" to JsonNumber.of(1)))
        assertEquals(
            JsonObject("a" to JsonNumber.of(1)).hashCode(),
            (JsonValue.parse("""{"a":1}""")).hashCode(),
        )
        assertFalse(JsonNumber("1") == JsonNumber("1.0"))
        assertEquals(JsonArray(JsonString("x")), JsonArray(listOf(JsonString("x"))))
    }

    @Test
    fun readsIntegersExactly() {
        val cases = mapOf(
            "0" to 0L, "-0" to 0L, "0.000" to 0L, "0e99999999999" to 0L, "-0.0e-5" to 0L,
            "12" to 12L, "-12" to -12L, "1.0" to 1L, "1e0" to 1L, "1E+2" to 100L, "1.5e1" to 15L,
            "1500e-2" to 15L, "0.015e3" to 15L, "0.5e1" to 5L,
            "9223372036854775807" to Long.MAX_VALUE, "-9223372036854775808" to Long.MIN_VALUE,
            "9.223372036854775807e18" to Long.MAX_VALUE, "92233720368547758070e-1" to Long.MAX_VALUE,
        )
        cases.forEach { (text, value) -> assertEquals(text, value, JsonNumber(text).toLongOrNull()) }
        listOf(
            "1.5", "1e-1", "0.1e0", "9223372036854775808", "-9223372036854775809", "1e19", "1e99999999999",
            "10000000000000000000", "123456789e-3",
        ).forEach { assertNull(it, JsonNumber(it).toLongOrNull()) }
        assertEquals(Int.MIN_VALUE, JsonNumber("-2147483648").toIntOrNull())
        assertNull(JsonNumber("-2147483649").toIntOrNull())
    }

    @Test
    fun readsLongNumbersInLinearTime() {
        // 900,000 digits fit in a 1 MiB message; reading them must not stall.
        val start = System.nanoTime()
        assertNull(JsonNumber("1" + "0".repeat(900_000)).toIntOrNull())
        assertEquals(1, JsonNumber("1." + "0".repeat(900_000)).toIntOrNull())
        assertNull(JsonNumber("1." + "0".repeat(900_000) + "1").toIntOrNull())
        assertTrue(System.nanoTime() - start < 2_000_000_000L)
    }

    @Test
    fun stopsEscapingAStringAtTheBudget() {
        val output = StringBuilder()
        // 2,000,000 control characters would be 12,000,002 bytes escaped.
        assertEquals(-1L, JsonWriter.writeString("\u0001".repeat(2_000_000), output, 1_048_576))
        assertTrue(output.length <= 1_048_576)
        assertEquals(8L, JsonWriter.writeString("\u0001", StringBuilder(), 8))
        assertEquals(-1L, JsonWriter.writeString("\u0001", StringBuilder(), 7))
        assertEquals(6L, JsonWriter.writeString("😀", StringBuilder(), 6))
        assertEquals(-1L, JsonWriter.writeString("😀", StringBuilder(), 5))
    }

    @Test
    fun followsTheListAndMapContracts() {
        val array = JsonArray(JsonString("x"), JsonNull)
        val list = listOf(JsonString("x"), JsonNull)
        assertTrue(array == list && list == array)
        assertEquals(list.hashCode(), array.hashCode())
        val obj = JsonObject("a" to JsonNumber.of(1), "b" to JsonNull)
        val map = mapOf("b" to JsonNull, "a" to JsonNumber.of(1))
        assertTrue(obj == map && map == obj)
        assertEquals(map.hashCode(), obj.hashCode())
        assertEquals(1, setOf<Any>(array, list).size)
    }

    // Java sees the collections as mutable ones. The casts below do what Java code can do without any.
    @Test
    fun refusesChangesThroughJavaViews() {
        val value = JsonObject("a" to JsonNumber("1"), "b" to JsonArray(JsonNumber("2"), JsonNumber("3")))
        val array = value["b"] as JsonArray
        fun refused(change: () -> Unit) {
            assertThrows(UnsupportedOperationException::class.java) { change() }
        }

        @Suppress("UNCHECKED_CAST")
        fun removeFirst(iterator: Iterator<*>) = (iterator as MutableIterator<Any?>).run {
            next()
            remove()
        }

        @Suppress("UNCHECKED_CAST")
        val entry = value.entries.first() as MutableMap.MutableEntry<String, JsonValue>
        refused { entry.setValue(JsonNull) }
        refused { removeFirst(value.entries.iterator()) }
        refused { removeFirst(value.keys.iterator()) }
        refused { removeFirst(value.values.iterator()) }
        refused { removeFirst(array.iterator()) }
        refused { removeFirst(array.listIterator()) }
        refused { removeFirst(array.subList(0, 1).iterator()) }
        assertEquals("""{"a":1,"b":[2,3]}""", value.toJsonText())
    }
}
