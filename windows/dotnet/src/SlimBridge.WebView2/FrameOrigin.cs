//
// Reads the document origin that the DevTools Protocol reports (issue #290,
// windows/README.md, "Origins and frames").
//

using System.Text.Json;

#if SLIMBRIDGE_WINUI
namespace ProjectFlora.SlimBridge.WinUI;
#else
namespace ProjectFlora.SlimBridge.WebView2;
#endif

/// <summary>
/// Reads the <c>Page.frameNavigated</c> event of the DevTools Protocol, which
/// is raised for each document that commits, in any frame.
/// </summary>
internal static class FrameOrigin
{
    /// <summary>
    /// Whether the top-level document that committed has an opaque origin, or
    /// <c>null</c> when <paramref name="eventJson"/> does not tell: it is an
    /// iframe's event, or it is not in the expected form.
    ///
    /// <c>false</c> is no evidence that the document keeps its URL's origin.
    /// Up to Chromium 158, <c>securityOrigin</c> is derived from the URL, so a
    /// document sandboxed by its response headers is reported as not opaque.
    /// </summary>
    public static bool? IsOpaque(string eventJson)
    {
        try
        {
            using JsonDocument document = JsonDocument.Parse(eventJson);
            if (document.RootElement.ValueKind != JsonValueKind.Object
                || !document.RootElement.TryGetProperty("frame", out JsonElement frame)
                || frame.ValueKind != JsonValueKind.Object
                || frame.TryGetProperty("parentId", out _)
                || !frame.TryGetProperty("securityOrigin", out JsonElement origin)
                || origin.ValueKind != JsonValueKind.String)
            {
                return null;
            }
            // Chromium writes an opaque origin as "://", an origin without a
            // scheme and a host. "null" is its standard serialization.
            return origin.GetString() is "://" or "null";
        }
        catch (JsonException)
        {
            return null;
        }
    }
}
