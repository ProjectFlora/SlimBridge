//
// The sandbox state machine behind the adapter's origin handling (issue
// #196): which document the CSP sandbox classification applies to, and when
// it changes. WebView2 raises WebResourceResponseReceived with no ordering
// guarantee against the other navigation events (its handler "will not block
// the WebView from processing the response"), so the classification of a
// document's response is tracked separately from the state of the committed
// document (windows/README.md, "Origins and frames").
//

namespace ProjectFlora.SlimBridge.WebView2;

/// <summary>
/// Tracks the CSP sandbox state of the top-level document (issue #196): the
/// navigation in progress, the classification of its response, and the
/// classification of the committed document that messages are judged by.
///
/// The state binds to the committed document, not to the response: the
/// classification is recorded when the document's response arrives
/// (<see cref="DocumentResponse"/>) and takes effect when the document begins
/// loading (<see cref="ContentLoading"/>), which WebView2 raises before any
/// of its content — including the document-start shim's hello — loads. A
/// message therefore always meets the state of the document that sent it, and
/// the document being left keeps its own state while a navigation is in
/// flight.
///
/// A document whose classification is unknown — one that committed before
/// its response was seen, the response event having no ordering guarantee —
/// is not judged by the previous document's classification: the previous
/// document cannot authorize it. It stays unknown for its whole life: a
/// response dispatched after the commit is ignored, because the event has no
/// ordering guarantee and the API offers no evidence that the response
/// belongs to the top-level navigation — a same-URL fetch or prefetch would
/// otherwise classify the committed document. A response that never arrives —
/// one synthesized by a service worker, or served from a cache without an
/// event — leaves the document unknown for its whole life: the documented gap
/// in windows/README.md.
///
/// A document that committed before the bridge attached is unknown for the
/// same reason — its navigation and response happened before the
/// subscriptions, and WebView2 offers no API to classify a document after the
/// fact — until the next observed navigation classifies its own document
/// (windows/README.md, "Origins and frames").
/// </summary>
internal sealed class SandboxTracker
{
    /// <summary>
    /// The URL of the navigation whose document response is still being waited
    /// for, without its fragment, or null when there is none.
    /// </summary>
    private string? _documentUrl;

    /// <summary>
    /// The iframe navigations since the last commit whose response was not
    /// seen yet, counted by URL without the fragment.
    /// </summary>
    private readonly Dictionary<string, int> _frameNavigations = new(StringComparer.Ordinal);

    /// <summary>
    /// The classification of the tracked document's response, or null while
    /// none has been seen.
    /// </summary>
    private bool? _pendingSandboxed;

    /// <summary>
    /// Whether the committed document is sandboxed into an opaque origin: the
    /// state messages are judged by. <c>null</c> while the classification is
    /// unknown: the document committed before its response was seen, or before
    /// the bridge attached, and the previous document's classification does
    /// not carry over to it.
    ///
    /// It starts as <c>null</c>: the initial document — or one that committed
    /// before the bridge attached — has no navigation for the tracker to wait
    /// on, and WebView2 offers no API to classify a document after the fact,
    /// so it stays unknown until the next observed navigation classifies its
    /// own document (windows/README.md, "Origins and frames").
    /// </summary>
    private bool? _documentSandboxed;

    /// <summary>
    /// Whether a navigation has started but its document has not committed yet.
    /// </summary>
    private bool _commitPending;

    /// <summary>
    /// Whether the current top-level document is sandboxed by its
    /// <c>Content-Security-Policy</c> headers into an opaque origin (issue
    /// #196), or <c>null</c> while its classification is unknown. A document
    /// that is not known to be plain — sandboxed or unknown — has its messages
    /// reported to the core without a source, so they are treated as opaque.
    /// </summary>
    public bool? DocumentSandboxed => _documentSandboxed;

    /// <summary>
    /// A top-level navigation begins (<c>NavigationStarting</c>, raised again
    /// for each redirect hop with the same navigation id): the tracked URL
    /// follows the chain, and the classification of the new document is
    /// unknown until its response is seen. The committed document's state is
    /// not touched here: a message from the document being left, arriving
    /// before the navigation commits, keeps that document's state.
    /// </summary>
    public void NavigationStarting(string url)
    {
        // The request is made without the fragment, and its response is
        // reported without it.
        _documentUrl = WithoutFragment(url);
        _pendingSandboxed = null;
        _commitPending = true;
    }

    /// <summary>
    /// Whether <paramref name="requestUri"/> is the URL of the document
    /// response the tracker waits for: the response handler checks it before
    /// reading any headers, and ignores every other response.
    /// </summary>
    public bool IsTrackedUrl(string? requestUri) =>
        _documentUrl is not null && string.Equals(requestUri, _documentUrl, StringComparison.Ordinal);

    /// <summary>
    /// The tracked document's response arrived: record its classification from
    /// the response's <c>Content-Security-Policy</c> values. The classification
    /// is only pending until the document commits (<see cref="ContentLoading"/>);
    /// the document being left keeps its own state until then. A response
    /// dispatched after the commit is ignored — the commit ends the tracking:
    /// the event has no ordering guarantee, and the API offers no evidence that
    /// a late same-URL response belongs to the top-level navigation, so it
    /// must not classify the committed document (issue #196). For the same
    /// reason, several responses can match one navigation hop before the
    /// commit: a restriction one of them carries is kept, whatever their
    /// order, so that an unrelated response cannot lift it. A response whose
    /// request is not a navigation is ignored. When the headers do not tell
    /// the document from an iframe and the response may be an iframe's
    /// (<paramref name="mayBeFrames"/>, from <see cref="TakeFrameResponse"/>),
    /// it can only sandbox the document: it is no evidence that the document
    /// is plain.
    /// </summary>
    public void DocumentResponse(
        IEnumerable<KeyValuePair<string, string>> requestHeaders, IEnumerable<string> policyValues, bool mayBeFrames = false)
    {
        // Not tracked, or the commit already happened and ended the tracking:
        // the response is not the committed document's, or comes too late to
        // classify it — ignored.
        if (_documentUrl is null || !_commitPending) return;
        RequestKind kind = KindOf(_documentUrl, requestHeaders);
        if (kind is not (RequestKind.Document or RequestKind.Navigation)) return;
        bool sandboxed = CspSandbox.Sandboxes(policyValues);
        if (kind == RequestKind.Navigation && mayBeFrames && !sandboxed) return;
        _pendingSandboxed = _pendingSandboxed == true || sandboxed;
    }

    /// <summary>
    /// An iframe (or <c>object</c>, <c>embed</c>) starts loading
    /// <paramref name="url"/> (<c>FrameNavigationStarting</c>, raised before
    /// its response and again for each redirect hop).
    /// </summary>
    public void FrameNavigationStarting(string url)
    {
        string key = WithoutFragment(url);
        _frameNavigations[key] = _frameNavigations.GetValueOrDefault(key) + 1;
    }

    /// <summary>
    /// Whether the response may be that of an iframe's navigation: one to its
    /// URL has started and its response was not seen yet. Every response is
    /// passed here first, and each one accounts for one iframe navigation.
    /// </summary>
    public bool TakeFrameResponse(string requestUri, IEnumerable<KeyValuePair<string, string>> requestHeaders)
    {
        if (!_frameNavigations.TryGetValue(requestUri, out int waiting)) return false;
        if (KindOf(requestUri, requestHeaders) is not (RequestKind.Frame or RequestKind.Navigation)) return false;
        if (waiting == 1) _frameNavigations.Remove(requestUri);
        else _frameNavigations[requestUri] = waiting - 1;
        return true;
    }

    private static string WithoutFragment(string url)
    {
        int fragment = url.IndexOf('#');
        return fragment < 0 ? url : url[..fragment];
    }

    /// <summary>What the headers of a request say about who made it.</summary>
    private enum RequestKind
    {
        /// <summary>The top-level document's navigation.</summary>
        Document,

        /// <summary>The navigation of an iframe, an <c>object</c>, or an <c>embed</c>.</summary>
        Frame,

        /// <summary>A navigation, of the top-level document or of an iframe.</summary>
        Navigation,

        /// <summary>A fetch, a prefetch, or anything else.</summary>
        Other,
    }

    /// <summary>
    /// <c>Sec-Fetch-Dest</c> decides the kind: the browser sets it, and a page
    /// cannot. WebView2 reports no Sec-Fetch headers for a virtual host, a
    /// request a service worker handles, and plain HTTP to a host other than
    /// the local one. There, <c>Upgrade-Insecure-Requests</c> marks a
    /// navigation. A page can set that one in a fetch, but the browser then
    /// adds <c>Origin</c> unless the page has the URL's own origin, and such a
    /// page gains nothing.
    /// </summary>
    private static RequestKind KindOf(string requestUri, IEnumerable<KeyValuePair<string, string>> requestHeaders)
    {
        string? destination = null;
        string? origin = null;
        bool upgradesInsecureRequests = false;
        foreach ((string name, string value) in requestHeaders)
        {
            if (name.Equals("Sec-Purpose", StringComparison.OrdinalIgnoreCase)) return RequestKind.Other;
            if (name.Equals("Sec-Fetch-Dest", StringComparison.OrdinalIgnoreCase)) destination = value;
            else if (name.Equals("Origin", StringComparison.OrdinalIgnoreCase)) origin = value;
            else if (name.Equals("Upgrade-Insecure-Requests", StringComparison.OrdinalIgnoreCase)) upgradesInsecureRequests = value == "1";
        }
        switch (destination)
        {
            case "document": return RequestKind.Document;
            case "iframe" or "frame" or "object" or "embed": return RequestKind.Frame;
            case not null: return RequestKind.Other;
        }
        if (!upgradesInsecureRequests) return RequestKind.Other;
        // A form POST carries an Origin too, so the URL's own is accepted.
        bool crossOrigin = origin is not null
            && !(Uri.TryCreate(requestUri, UriKind.Absolute, out Uri? uri) && uri.GetLeftPart(UriPartial.Authority) == origin);
        return crossOrigin ? RequestKind.Other : RequestKind.Navigation;
    }

    /// <summary>
    /// The document begins loading (<c>ContentLoading</c>, raised before any
    /// of its content loads): bind the pending classification to the committed
    /// document. With no response seen the classification is unknown for the
    /// document's whole life: the previous document's classification does not
    /// carry over to it, and cannot authorize it (issue #196), and a response
    /// dispatched after the commit is ignored. The tracking ends here either
    /// way. A <c>ContentLoading</c> with no navigation in progress —
    /// the initial document, or one the tracker never saw start — changes
    /// nothing.
    /// </summary>
    public void ContentLoading()
    {
        if (_commitPending)
        {
            // The response was seen: the document takes its classification.
            // It was not: the document stays unknown, fail-closed.
            _documentSandboxed = _pendingSandboxed;
        }
        _documentUrl = null;
        _pendingSandboxed = null;
        _commitPending = false;
        // The iframes went away with the document they were in.
        _frameNavigations.Clear();
    }
}