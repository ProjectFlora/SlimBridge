package net.projectflora.slimbridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Parsing, normalization, and matching of origins for the per-module
 * allowlist, mirroring the Apple adapter's OriginTests.swift.
 */
class OriginTest {
    @Test
    fun parsesAndNormalizesAllowlistEntries() {
        assertEquals("https://app.example", WebOrigin.parse("https://app.example")?.describe())
        assertEquals("https://app.example", WebOrigin.parse("https://app.example/")?.describe())
        assertEquals("https://app.example", WebOrigin.parse("HTTPS://App.EXAMPLE:443")?.describe())
        assertEquals("http://app.example", WebOrigin.parse("http://app.example:80")?.describe())
        assertEquals("http://app.example:8080", WebOrigin.parse("http://app.example:8080")?.describe())
        assertEquals("https://app.example:80", WebOrigin.parse("https://app.example:80")?.describe())
        assertEquals("slimbridge-test://app", WebOrigin.parse("slimbridge-test://app")?.describe())
        assertEquals("http://127.0.0.1:3000", WebOrigin.parse("http://127.0.0.1:3000")?.describe())
        assertEquals("http://[::1]:8080", WebOrigin.parse("http://[::1]:8080")?.describe())
        assertEquals("https://[::1]", WebOrigin.parse("https://[::1]:443/")?.describe())
        assertEquals("http://app.example:65535", WebOrigin.parse("http://app.example:65535")?.describe())
    }

    @Test
    fun lowercasesTheHostsOfEveryScheme() {
        // The platform lowercases the host of every origin it reports, custom
        // schemes included, so entries are compared in lowercase too.
        assertEquals("slimbridge-test://app", WebOrigin.parse("SlimBridge-Test://APP")?.describe())
        assertEquals("https://app.example", WebOrigin.parse("HTTPS://APP.example")?.describe())

        val rule = OriginRule.parse(AllowedOrigins.Origins(setOf("slimbridge-test://App")))
        assertTrue(rule.allows(WebOrigin.fromParts("slimbridge-test", "app", 0)))
        assertTrue(!rule.allows(WebOrigin.fromParts("slimbridge-test", "other", 0)))

        val special = OriginRule.parse(AllowedOrigins.Origins(setOf("https://app.example")))
        assertTrue(special.allows(WebOrigin.fromParts("https", "APP.example", 443)))
    }

    @Test
    fun keepsAnExplicitZeroPortApart() {
        // The platform reports 0 both for an omitted port and for an explicit
        // `:0`, which the URL Standard treats as another origin.
        val explicit = WebOrigin.fromParts("slimbridge-test", "app", 0, explicitZeroPort = true)
        assertEquals("slimbridge-test://app:0", explicit?.describe())
        assertNotEquals(explicit, WebOrigin.fromParts("slimbridge-test", "app", 0))
        assertEquals(
            WebOrigin.fromParts("https", "app.example", 443, explicitZeroPort = true),
            WebOrigin.parse("https://app.example"),
        )

        val rule = OriginRule.parse(AllowedOrigins.Origins(setOf("slimbridge-test://app")))
        assertTrue(!rule.allows(explicit))
        val any = OriginRule.parse(AllowedOrigins.AnyOrigin)
        assertTrue(any.allows(explicit))
    }

    @Test
    fun keepsInternationalizedHostsInTheirASCIIForm() {
        // The platform reports the ASCII (Punycode) form, which a Unicode
        // decoder would expand.
        assertEquals("https://xn--bcher-kva.example", WebOrigin.parse("https://xn--bcher-kva.example")?.describe())
        assertEquals(
            WebOrigin.fromParts("https", "xn--bcher-kva.example", 8443),
            WebOrigin.parse("https://XN--Bcher-KVA.example:8443/"),
        )
        assertNull(WebOrigin.parse("https://b\u00fccher.example"))
    }

    @Test
    fun canonicalizesIPv6Hosts() {
        // The platform serializes IPv6 hosts as the URL Standard does, so an
        // entry written another way must still match.
        assertEquals("http://[::1]:8080", WebOrigin.parse("http://[0:0:0:0:0:0:0:1]:8080")?.describe())
        assertEquals("https://[2001:db8::1:0:0:1]", WebOrigin.parse("https://[2001:DB8:0000:0:1:0:0:1]")?.describe())
        assertEquals("https://[::ffff:c0a8:1]", WebOrigin.parse("https://[::ffff:192.168.0.1]")?.describe())

        val rule = OriginRule.parse(AllowedOrigins.Origins(setOf("http://[0:0:0:0:0:0:0:1]:8080")))
        assertTrue(rule.allows(WebOrigin.fromParts("http", "[::1]", 8080)))
        assertTrue(rule.allows(WebOrigin.fromParts("http", "::1", 8080)))
        assertTrue(!rule.allows(WebOrigin.fromParts("http", "::2", 8080)))

        val expected = mapOf(
            "::" to "::", "::1" to "::1", "1::" to "1::", "1:0:0:0:0:0:0:0" to "1::",
            "1:0:0:2:0:0:0:3" to "1:0:0:2::3", "1:0:0:2:0:0:3:4" to "1::2:0:0:3:4",
            "1:0:2:3:4:5:6:7" to "1:0:2:3:4:5:6:7", "0001:02:003:4:5:6:7:8" to "1:2:3:4:5:6:7:8",
            "::0.0.0.1" to "::1", "1:2:3:4:5:6:1.2.3.4" to "1:2:3:4:5:6:102:304",
        )
        for ((text, expectedText) in expected) {
            assertEquals(text, expectedText, WebOrigin.serializeIPv6(text))
        }
        val invalid = listOf(
            ":", ":1", "1:", "1::2::3", "1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8:9", "1:2:3:4:5:6:7::8",
            "12345::", "::1.2.3", "::1.2.3.4.5", "::1.2.3.256", "::01.2.3.4", "1:2:3:4:5:6:7:1.2.3.4", "::1.2.3.4:5",
        )
        for (text in invalid) {
            assertNull(text, WebOrigin.serializeIPv6(text))
        }
    }

    @Test
    fun canonicalizesIPv4Hosts() {
        // The platform parses the host of a special scheme that ends in a
        // number as an IPv4 address and reports it in dotted decimal, so an
        // entry written another way must still match.
        assertEquals("http://127.0.0.1:3000", WebOrigin.parse("http://127.1:3000")?.describe())
        assertEquals("http://127.0.0.1", WebOrigin.parse("http://0x7F.0.0.1")?.describe())
        assertEquals("https://127.0.0.1", WebOrigin.parse("https://0177.0.0.1/")?.describe())
        assertEquals("ws://127.0.0.1", WebOrigin.parse("ws://2130706433")?.describe())
        // Other schemes have opaque hosts, which are not parsed as IPv4 addresses.
        assertEquals("slimbridge-test://127.1", WebOrigin.parse("slimbridge-test://127.1")?.describe())

        val rule = OriginRule.parse(AllowedOrigins.Origins(setOf("http://127.1:3000")))
        assertTrue(rule.allows(WebOrigin.fromParts("http", "127.0.0.1", 3000)))
        assertTrue(!rule.allows(WebOrigin.fromParts("http", "127.0.0.2", 3000)))

        val expected = mapOf(
            "1.2.3.4" to "1.2.3.4", "127.1" to "127.0.0.1", "127.0.1" to "127.0.0.1",
            "192.168.257" to "192.168.1.1", "2130706433" to "127.0.0.1", "0x7F000001" to "127.0.0.1",
            "0x7f.1" to "127.0.0.1", "0177.0.0.1" to "127.0.0.1", "010.0x10.0" to "8.16.0.0",
            "127.0.0.1." to "127.0.0.1", "0x" to "0.0.0.0", "0" to "0.0.0.0", "255.255.255.255" to "255.255.255.255",
        )
        for ((text, expectedText) in expected) {
            assertEquals(text, expectedText, WebOrigin.serializeIPv4(text))
        }
        val invalid = listOf(
            "", ".", "1..2", "1.2.3.4.5", "256.0.0.1", "1.2.3.256", "1.2.65536", "4294967296",
            "99999999999999999999999", "09.1.1.1", "0x1g", "app.123", "1.2.3.4..",
        )
        for (text in invalid) {
            assertNull(text, WebOrigin.serializeIPv4(text))
        }
    }

    @Test
    fun rejectsEntriesThatAreNotOrigins() {
        val invalid = listOf(
            "", "app.example", "https://", "https://app.example/path", "https://app.example?q=1",
            "https://app.example#top", "https://user@app.example", "https://user:pw@app.example",
            "https://app.example:0", "https://*.app.example", "*", "about:blank", "mailto:a@app.example",
            // Explicit ports must be digits in 1...65535.
            "https://app.example:", "https://app.example:65536", "https://app.example:99999999999999999999",
            "https://app.example:-1", "https://app.example:+443", "https://app.example:44a",
            "https://app.example:%34%34%33", "http://[::1]:", "http://[::1]:99999999999999999999",
            // Invalid IPv6 addresses.
            "http://[1::2::3]", "http://[1:2:3]",
            // A bracketed host must be an IPv6 address: it needs a colon, so
            // `[abcd]` is not one (it is not the host name `abcd` either).
            "https://[abcd]", "https://[123]", "https://[:::]",
            // Hosts of special schemes that end in a number but are not valid
            // IPv4 addresses.
            "http://256.0.0.1", "http://1.2.3.4.5", "https://app.123", "https://09.0.0.1",
            // Percent-encoded hosts.
            "https://app%2Eexample", "https://%61pp.example",
        )
        for (text in invalid) {
            assertNull(text, WebOrigin.parse(text))
        }
    }

    @Test
    fun createsOriginsFromPlatformParts() {
        // The platform reports port 0 for the scheme's default port.
        assertEquals(WebOrigin.parse("https://app.example"), WebOrigin.fromParts("https", "app.example", 0))
        assertEquals(WebOrigin.parse("https://app.example"), WebOrigin.fromParts("https", "app.example", 443))
        assertEquals("http://app.example:8080", WebOrigin.fromParts("http", "app.example", 8080)?.describe())
        assertEquals("http://[::1]:8080", WebOrigin.fromParts("http", "[::1]", 8080)?.describe())
        assertEquals(WebOrigin.fromParts("http", "[::1]", 8080), WebOrigin.fromParts("http", "::1", 8080))
        // Opaque origins.
        assertNull(WebOrigin.fromParts("", "", 0))
        assertNull(WebOrigin.fromParts("file", "", 0))
    }

    @Test
    fun rulesMatchExactOrigins() {
        val rule = OriginRule.parse(AllowedOrigins.Origins(setOf("https://app.example", "http://localhost:3000")))
        assertTrue(rule.allows(WebOrigin.fromParts("https", "app.example", 0)))
        assertTrue(rule.allows(WebOrigin.fromParts("http", "localhost", 3000)))
        assertTrue(!rule.allows(WebOrigin.fromParts("http", "app.example", 0)))
        assertTrue(!rule.allows(WebOrigin.fromParts("https", "www.app.example", 0)))
        assertTrue(!rule.allows(WebOrigin.fromParts("https", "app.example", 8443)))
        assertTrue(!rule.allows(WebOrigin.fromParts("http", "localhost", 0)))
        assertTrue(!rule.allows(null))

        val empty = OriginRule.parse(AllowedOrigins.Origins(emptySet()))
        assertTrue(!empty.allows(WebOrigin.fromParts("https", "app.example", 0)))

        val any = OriginRule.parse(AllowedOrigins.AnyOrigin)
        assertTrue(any.allows(WebOrigin.fromParts("https", "evil.example", 0)))
        assertTrue(any.allows(null))
    }

    @Test
    fun rulesRejectInvalidEntries() {
        assertThrows(BridgeOriginException::class.java) {
            OriginRule.parse(AllowedOrigins.Origins(setOf("https://app.example", "app.example")))
        }
        assertThrows(BridgeOriginException::class.java) {
            OriginRule.parse(AllowedOrigins.Origins(setOf("https://app.example:99999999999999999999")))
        }
    }

    @Test
    fun moduleNames() {
        assertTrue(ProtocolRules.isValidModuleName("math"))
        assertTrue(ProtocolRules.isValidModuleName("myModule2"))
        assertTrue(!ProtocolRules.isValidModuleName(""))
        assertTrue(!ProtocolRules.isValidModuleName("Math"))
        assertTrue(!ProtocolRules.isValidModuleName("math.add"))
        assertTrue(!ProtocolRules.isValidModuleName("my-module"))
        assertEquals("math", ProtocolRules.moduleOf("math.add"))
        assertEquals("a", ProtocolRules.moduleOf("a.b.c"))
    }
}
