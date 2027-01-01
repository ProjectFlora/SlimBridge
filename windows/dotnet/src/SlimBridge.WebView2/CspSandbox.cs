//
// The CSP sandbox check behind the adapter's origin handling (issue #196):
// whether a top-level document's enforcing Content-Security-Policy headers
// sandbox it into an opaque origin, so the adapter can treat it as opaque
// like the Apple and Android adapters do (windows/README.md, "Origins and
// frames").
//

#if SLIMBRIDGE_WINUI
namespace ProjectFlora.SlimBridge.WinUI;
#else
namespace ProjectFlora.SlimBridge.WebView2;
#endif

/// <summary>
/// Reads the <c>sandbox</c> directive of the enforcing
/// <c>Content-Security-Policy</c> response headers (issue #196). A document
/// served with <c>sandbox</c> and without <c>allow-same-origin</c> has an
/// opaque security origin in the browser, while WebView2 still reports its
/// URL as the message <c>Source</c>; the adapter treats such a document as
/// opaque.
///
/// The directive can only be delivered by an enforcing response header: it is
/// ignored in a <c>&lt;meta&gt;</c> element and in
/// <c>Content-Security-Policy-Report-Only</c> (CSP Level 3, the HTML spec's
/// http-equiv processing), so no other delivery path sandboxes a document.
/// </summary>
internal static class CspSandbox
{
    /// <summary>
    /// Whether any of the <c>Content-Security-Policy</c> header values
    /// sandboxes the document into an opaque origin: a <c>sandbox</c>
    /// directive without an <c>allow-same-origin</c> token. A header value is
    /// a policy list — comma-separated policies, all applying as the most
    /// restrictive — and within a policy the browser applies the first
    /// <c>sandbox</c> directive and ignores later duplicates (CSP Level 3),
    /// so the check reads exactly those directives. Several headers of one
    /// response also apply as the most restrictive policy, so one sandboxing
    /// header is enough; a directive that carries <c>allow-same-origin</c>
    /// does not sandbox into an opaque origin by itself. Directive names and
    /// tokens are compared case-insensitively, as CSP compares them.
    /// </summary>
    public static bool Sandboxes(IEnumerable<string?> headerValues)
    {
        foreach (string? value in headerValues)
        {
            if (value is null) continue;
            // A header value is a policy list: comma-separated policies, all
            // of which apply as the most restrictive (CSP3, serialized-policy-
            // list), and each policy is a ";"-separated series of directives.
            // A directive's name and value never contain ";" or ",", so the
            // two separators are unambiguous.
            foreach (string policy in value.Split(','))
            {
                // Within one policy the browser applies the first directive of
                // a name and ignores later duplicates (CSP3, parse a
                // serialized CSP), so only the first sandbox directive decides
                // the policy: a duplicate that lacks allow-same-origin after
                // an effective one does not sandbox the document further.
                bool sandboxSeen = false;
                foreach (string directive in policy.Split(';', StringSplitOptions.TrimEntries))
                {
                    string[] tokens = directive.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
                    if (tokens.Length == 0 || !tokens[0].Equals("sandbox", StringComparison.OrdinalIgnoreCase)) continue;
                    if (sandboxSeen) continue;
                    sandboxSeen = true;
                    // The directive sandboxes the document; only allow-same-origin
                    // keeps its own origin.
                    bool sameOrigin = false;
                    for (int i = 1; i < tokens.Length; i++)
                    {
                        if (tokens[i].Equals("allow-same-origin", StringComparison.OrdinalIgnoreCase))
                        {
                            sameOrigin = true;
                            break;
                        }
                    }
                    if (!sameOrigin) return true;
                }
            }
        }
        return false;
    }
}