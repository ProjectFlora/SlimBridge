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
/// document cannot authorize it. Until its response is classified, the
/// adapter reports its messages without an origin (issue #196). A response
/// dispatched after the commit (no ordering guarantee) is applied at once; a
/// response that never arrives — one synthesized by a service worker, or
/// served from a cache without an event — leaves the document unknown for its
/// whole life: the documented gap in windows/README.md.
/// </summary>
internal sealed class SandboxTracker
{
    /// <summary>
    /// The URL of the navigation whose document response is still being waited
    /// for, or null when there is none.
    /// </summary>
    private string? _documentUrl;

    /// <summary>
    /// The classification of the tracked document's response, or null while
    /// none has been seen.
    /// </summary>
    private bool? _pendingSandboxed;

    /// <summary>
    /// Whether the committed document is sandboxed into an opaque origin: the
    /// state messages are judged by. <c>null</c> while the classification is
    /// unknown: the document committed before its response was seen, and the
    /// previous document's classification does not carry over to it.
    ///
    /// It starts as <c>false</c>: a document that committed before the bridge
    /// attached (or the initial <c>about:blank</c>) has no navigation for the
    /// tracker to wait on, and WebView2 offers no API to classify a document
    /// after the fact, so it keeps the URL-origin treatment until the next
    /// observed navigation classifies its own document — the documented
    /// exception in windows/README.md ("Origins and frames"), which the
    /// conformance suite's late-attachment contract depends on.
    /// </summary>
    private bool? _documentSandboxed = false;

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
        _documentUrl = url;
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
    /// the response's <c>Content-Security-Policy</c> values. Before the
    /// document commits, the classification is only pending — the document
    /// being left keeps its own state until the commit. A response dispatched
    /// after the commit is applied at once and ends the tracking, so later
    /// fetches of the same URL do not change the state.
    /// </summary>
    /// <returns><c>true</c> when the response was dispatched after the commit
    /// and its classification was applied at once — the committed document's
    /// state changed, and the adapter reports it to the core; <c>false</c>
    /// when the classification is only recorded as pending, or when no
    /// navigation is being tracked.</returns>
    public bool DocumentResponse(IEnumerable<string> policyValues)
    {
        if (_documentUrl is null) return false;
        bool sandboxed = CspSandbox.Sandboxes(policyValues);
        if (_commitPending)
        {
            _pendingSandboxed = sandboxed;
            return false;
        }
        _documentSandboxed = sandboxed;
        _documentUrl = null;
        return true;
    }

    /// <summary>
    /// The document begins loading (<c>ContentLoading</c>, raised before any
    /// of its content loads): bind the pending classification to the committed
    /// document. With no response seen the classification is unknown until a
    /// response for the tracked URL arrives: the previous document's
    /// classification does not carry over to it, and cannot authorize it
    /// (issue #196). A <c>ContentLoading</c> with no navigation in progress —
    /// the initial document, or one the tracker never saw start — changes
    /// nothing.
    /// </summary>
    public void ContentLoading()
    {
        if (_pendingSandboxed.HasValue)
        {
            _documentSandboxed = _pendingSandboxed.Value;
            _documentUrl = null;
        }
        else if (_commitPending)
        {
            _documentSandboxed = null;
        }
        _commitPending = false;
    }
}