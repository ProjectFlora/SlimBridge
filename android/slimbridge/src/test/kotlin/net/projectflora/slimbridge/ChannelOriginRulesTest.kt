package net.projectflora.slimbridge

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The channel origin rules of `Bridge.attach`, as `BridgeCore.pageStarted`
 * matches the web view's URL against them (issue #243): a page whose URL
 * matches a rule can use the channel and post; one outside never posts.
 */
class ChannelOriginRulesTest {
    @Test
    fun exactOriginMatchesTheSameOrigin() {
        val rules = ChannelOriginRules(setOf("https://app.example"))
        assertTrue(rules.allows("https://app.example/"))
        assertTrue(rules.allows("https://app.example/assets/web/index.html?q=1#f"))
        assertTrue(rules.allows("https://app.example"))
        assertFalse(rules.allows("http://app.example/"))
        assertFalse(rules.allows("https://www.app.example/"))
        assertFalse(rules.allows("https://other.example/"))
        assertFalse(rules.allows("https://app.example.evil/"))
    }

    @Test
    fun portsCompareAfterNormalization() {
        val rules = ChannelOriginRules(setOf("https://app.example"))
        // An absent port is the scheme's default: :443 for https.
        assertTrue(rules.allows("https://app.example:443/"))
        assertFalse(rules.allows("https://app.example:8443/"))
        val withPort = ChannelOriginRules(setOf("https://app.example:8443"))
        assertTrue(withPort.allows("https://app.example:8443/"))
        assertFalse(withPort.allows("https://app.example/"))
    }

    @Test
    fun schemeAndHostAreCaseInsensitive() {
        val rules = ChannelOriginRules(setOf("HTTPS://App.Example"))
        assertTrue(rules.allows("https://APP.example/Path"))
    }

    @Test
    fun ipLiteralsMatchTheNormalizedAddress() {
        val v4 = ChannelOriginRules(setOf("https://127.0.0.1"))
        assertTrue(v4.allows("https://127.0.0.1/"))
        // The URL Standard writes 127.1 as 127.0.0.1.
        assertTrue(v4.allows("https://127.1/"))
        assertFalse(v4.allows("https://127.0.0.2/"))
        val v6 = ChannelOriginRules(setOf("https://[::1]:99"))
        assertTrue(v6.allows("https://[::1]:99/"))
        assertTrue(v6.allows("https://[0:0:0:0:0:0:0:1]:99/"))
        assertFalse(v6.allows("https://[::1]/"))
    }

    @Test
    fun subdomainPatternMatchesSubdomainsButNotTheApex() {
        val rules = ChannelOriginRules(setOf("https://*.example.com"))
        // The pattern matches subdomains at any depth, not the host itself.
        assertFalse(rules.allows("https://example.com/"))
        assertTrue(rules.allows("https://foo.example.com/"))
        assertTrue(rules.allows("https://foo.bar.example.com/"))
        assertTrue(rules.allows("https://foo.example.com:443/x"))
        assertFalse(rules.allows("https://notexample.com/"))
        assertFalse(rules.allows("https://foo.notexample.com/"))
        assertFalse(rules.allows("https://example.com.evil/"))
        val withPort = ChannelOriginRules(setOf("https://*.example.com:8443"))
        assertTrue(withPort.allows("https://foo.example.com:8443/"))
        assertFalse(withPort.allows("https://foo.example.com/"))
    }

    @Test
    fun wildcardMatchesAnyOrigin() {
        val rules = ChannelOriginRules(setOf("*"))
        assertTrue(rules.allows("https://anything.example/"))
        assertTrue(rules.allows("about:blank"))
        assertTrue(rules.allows(null))
    }

    @Test
    fun customSchemeRuleMatchesAnyUrlOfTheScheme() {
        val rules = ChannelOriginRules(setOf("my-app-scheme://"))
        assertTrue(rules.allows("my-app-scheme://anything/"))
        assertFalse(rules.allows("https://anything/"))
    }

    @Test
    fun urlsWithoutAnOriginMatchNothingButTheWildcard() {
        val rules = ChannelOriginRules(setOf("https://app.example"))
        assertFalse(rules.allows("about:blank"))
        assertFalse(rules.allows("data:text/html,x"))
        assertFalse(rules.allows("file:///android_asset/x"))
        assertFalse(rules.allows("https:///x"))
        assertFalse(rules.allows(""))
        assertFalse(rules.allows(null))
    }

    @Test
    fun userInfoIsNotPartOfTheOrigin() {
        val rules = ChannelOriginRules(setOf("https://app.example"))
        // The URL Standard derives the origin from the scheme, the host, and
        // the port: a page at a URL with user info has the origin without it,
        // and the platform's message listener admits it by that origin, so the
        // hook admits it too.
        assertTrue(rules.allows("https://user:pass@app.example/"))
        assertTrue(rules.allows("https://user@app.example/assets/x?q=1#f"))
        assertTrue(rules.allows("https://@app.example/"))
        // The user info may itself hold "@": the host is what follows the
        // authority's last "@", where the platform's URL parser splits it.
        assertTrue(rules.allows("https://a@b@app.example/"))
        assertTrue(rules.allows("https://user:pa@ss@app.example/"))
        // The host after the "@" is the page's host: user info cannot make a
        // page look like it comes from an allowed origin.
        assertFalse(rules.allows("https://app.example@evil.example/"))
        assertFalse(rules.allows("https://user:pass@evil.example/"))
        val v6 = ChannelOriginRules(setOf("https://[::1]:99"))
        assertTrue(v6.allows("https://user@[::1]:99/"))
    }

    @Test
    fun malformedRulesMatchNoPage() {
        val rules = ChannelOriginRules(setOf("garbage", "https://", "http://", "https://*", "https://app.example/x?q"))
        assertFalse(rules.allows("https://app.example/"))
        assertFalse(rules.allows("https://anything/"))
    }
}