//
// The channel origin rules of Bridge.attach, in the syntax of
// WebViewCompat.addWebMessageListener (issue #243): they decide which pages
// get the shim and the message listener, so the page-start hook can tell
// whether the page it announces can use the channel.
//

package net.projectflora.slimbridge

/**
 * The origin rules [Bridge.attach] gives the channel, parsed once. A page can
 * use the channel when its URL matches one of the rules: a page outside them
 * gets neither the shim nor the message listener, so it never posts.
 *
 * The syntax is the one of `WebViewCompat.addWebMessageListener`:
 * `scheme://host[:port]` matches that origin; a host written with a `*.`
 * prefix matches any subdomain of that host (not the host itself), with an
 * optional port; `scheme://` matches any URL of a custom scheme; and `*`
 * matches any origin. A rule in no form of this syntax matches no page, as
 * it does on the platform. An origin is compared as [WebOrigin] normalizes
 * it: the same scheme, host, and port, an absent port being the scheme's
 * default.
 */
internal class ChannelOriginRules(rules: Set<String>) {
    /**
     * One parsed rule: an exact origin, a `*.` subdomain pattern (the suffix
     * and the port it matches), or a custom scheme alone.
     */
    private sealed class Rule {
        /** The scheme every rule matches. */
        abstract val scheme: String

        class Exact(override val scheme: String, val origin: WebOrigin) : Rule()
        class Subdomain(override val scheme: String, val suffix: String, val port: Int?) : Rule()
        class SchemeOnly(override val scheme: String) : Rule()
    }

    private val matchAll = WILDCARD in rules
    private val parsed = rules.filterNot { it == WILDCARD }.mapNotNull { parseRule(it) }

    /**
     * Whether the page at [url] can use the channel. [url] is the web view's
     * URL at the hook: `null` before a page loaded or when it cannot be read,
     * and an opaque origin (`about:blank`, `data:`, `file:`) has none. Such a
     * URL matches no rule but [WILDCARD].
     */
    fun allows(url: String?): Boolean {
        if (matchAll) return true
        val origin = url?.let { originOf(it) } ?: return false
        return parsed.any { it.matches(origin) }
    }

    private fun Rule.matches(page: WebOrigin): Boolean {
        if (page.scheme != scheme) return false
        return when (this) {
            is Rule.Exact -> page == origin
            is Rule.Subdomain -> page.port == port && page.host.endsWith(".$suffix")
            is Rule.SchemeOnly -> true
        }
    }

    /**
     * Parses one rule, or returns `null` when it is in no form of the syntax,
     * so that it matches no page.
     */
    private fun parseRule(rule: String): Rule? {
        val separator = rule.indexOf("://")
        if (separator <= 0) return null
        val scheme = rule.substring(0, separator)
        val authority = rule.substring(separator + 3)
        if (authority.startsWith("$WILDCARD.")) {
            // A subdomain pattern: what follows "*." is the suffix, with its port.
            val parsed = WebOrigin.parse("$scheme://${authority.drop(WILDCARD.length + 1)}") ?: return null
            return Rule.Subdomain(parsed.scheme, parsed.host, parsed.port)
        }
        if (authority.isEmpty()) {
            // A custom-scheme rule matches any URL of the scheme. http and
            // https need a host, so an empty one is not a rule.
            return if (scheme.lowercase() in HOST_REQUIRED_SCHEMES) null else Rule.SchemeOnly(scheme.lowercase())
        }
        val origin = WebOrigin.parse(rule) ?: return null
        return Rule.Exact(origin.scheme, origin)
    }

    /**
     * The origin of a page URL: the scheme and the authority up to the first
     * `/`, `?`, or `#`, parsed as [WebOrigin] does. The URL Standard derives
     * the origin from the scheme, the host, and the port only, so user info
     * (`user:pass@`) is not part of a page URL's origin: it is dropped before
     * parsing, at the authority's last `@`, where the platform's URL parser
     * splits it (`https://a@b@app.example/` has the origin
     * `https://app.example`). `null` when the URL has no origin: no `://`, an
     * authority that is empty once the user info is dropped, or a scheme or
     * host the parser refuses.
     */
    private fun originOf(url: String): WebOrigin? {
        val separator = url.indexOf("://")
        if (separator <= 0) return null
        var authority = url.substring(separator + 3)
        val end = authority.indexOfFirst { it == '/' || it == '?' || it == '#' }
        if (end >= 0) authority = authority.substring(0, end)
        // The user info before the authority's last "@" is not part of the
        // origin: https://user@app.example/ has the origin https://app.example.
        val userInfoEnd = authority.lastIndexOf('@')
        if (userInfoEnd >= 0) authority = authority.substring(userInfoEnd + 1)
        if (authority.isEmpty()) return null
        return WebOrigin.parse("${url.substring(0, separator)}://$authority")
    }

    private companion object {
        /** The rule that matches any origin. */
        const val WILDCARD = "*"

        /** The schemes whose rules need a host. */
        val HOST_REQUIRED_SCHEMES = setOf("http", "https")
    }
}