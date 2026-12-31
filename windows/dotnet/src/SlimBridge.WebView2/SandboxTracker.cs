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
/// (<see cref="Response"/>) and takes effect when the document begins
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
/// Navigations can overlap: a new one can start before the previous document
/// commits. Each navigation is tracked by its id, and a commit takes the
/// classification of its own navigation. A response has no navigation id, so
/// one that may belong to another request for the same URL never classifies
/// the document as plain.
///
/// A document that committed before the bridge attached is unknown for the
/// same reason — its navigation and response happened before the
/// subscriptions, and WebView2 offers no API to classify a document after the
/// fact — until the next observed navigation classifies its own document
/// (windows/README.md, "Origins and frames").
/// </summary>
internal sealed class SandboxTracker
{
    /// <summary>A top-level navigation whose document has not committed yet.</summary>
    private sealed class Navigation(ulong id, string url)
    {
        public ulong Id { get; } = id;

        /// <summary>The URL of the current redirect hop, without its fragment.</summary>
        public string Url { get; set; } = url;

        /// <summary>Whether a response that can be this navigation's was seen.</summary>
        public bool Answered { get; set; }

        /// <summary>The classification of the response, or <c>null</c> while it is unknown.</summary>
        public bool? Sandboxed { get; set; }

        /// <summary>Whether the browser reported an opaque origin for the document (<see cref="FrameNavigated"/>).</summary>
        public bool Opaque { get; set; }

        /// <summary>Whether that report was certainly this navigation's own.</summary>
        public bool Reported { get; set; }
    }

    /// <summary>The navigations in progress, oldest first.</summary>
    private readonly List<Navigation> _navigations = new();

    /// <summary>
    /// The iframe navigations since the last commit whose response was not
    /// seen yet, counted by URL without the fragment.
    /// </summary>
    private readonly Dictionary<string, int> _frameNavigations = new(StringComparer.Ordinal);

    /// <summary>
    /// The URL of the committed document when its response was not seen before
    /// the commit: that response may still arrive during the next navigation.
    /// </summary>
    private string? _unansweredUrl;

    /// <summary>
    /// How many documents committed without a report of the browser that was
    /// certainly their own (<see cref="FrameNavigated"/>), less the reports
    /// that came since. While it is not zero, a report may be the current
    /// document's late one, even when a navigation is in progress. A report
    /// that never comes leaves the count too high, which only makes an opaque
    /// report apply to the document being left as well.
    /// </summary>
    private int _missingReports;

    /// <summary>
    /// Whether the current top-level document is sandboxed by its
    /// <c>Content-Security-Policy</c> headers into an opaque origin (issue
    /// #196), or the browser reported an opaque origin for it (issue #290).
    /// <c>null</c> while its classification is unknown: its response
    /// was not seen before the commit, or it committed before the bridge
    /// attached. A document that is not known to be plain — sandboxed or
    /// unknown — has its messages reported to the core without a source, so
    /// they are treated as opaque.
    /// </summary>
    public bool? DocumentSandboxed { get; private set; }

    /// <summary>
    /// A top-level navigation begins (<c>NavigationStarting</c>, raised again
    /// for each redirect hop with the same navigation id): the tracked URL
    /// follows the chain, and the classification of the new document is
    /// unknown until its response is seen. The committed document's state is
    /// not touched here: a message from the document being left, arriving
    /// before the navigation commits, keeps that document's state.
    /// </summary>
    public void NavigationStarting(ulong id, string url)
    {
        // The request is made without the fragment, and its response is
        // reported without it.
        string key = WithoutFragment(url);
        Navigation? hop = _navigations.Find(navigation => navigation.Id == id);
        if (hop is null)
        {
            _navigations.Add(new Navigation(id, key));
            return;
        }
        hop.Url = key;
        hop.Answered = false;
        hop.Sandboxed = null;
    }

    /// <summary>
    /// A top-level navigation ended (<c>NavigationCompleted</c>). One that
    /// ends without a commit was aborted, was a download, or had no content.
    /// WebView2 does not report the response of an aborted navigation later: a
    /// test on the CI windows job pins that.
    ///
    /// One that succeeds without a commit restored a page from the
    /// back/forward cache: the current classification is another document's,
    /// so the restored one is unknown. Runtime 159 raises
    /// <c>ContentLoading</c> for a restore, which has the same result earlier
    /// (issue #290). Returns whether that happened.
    /// </summary>
    public bool NavigationCompleted(ulong id, bool succeeded)
    {
        bool withoutCommit = _navigations.RemoveAll(navigation => navigation.Id == id) > 0;
        if (!withoutCommit || !succeeded) return false;
        DocumentSandboxed = null;
        _missingReports++;
        return true;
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
    /// Whether a navigation, of the top-level document or of an iframe, waits
    /// for a response from <paramref name="requestUri"/>, or the committed
    /// document's was not seen yet: the response handler checks it before
    /// reading any headers, and ignores every other response.
    /// </summary>
    public bool IsTrackedUrl(string requestUri) =>
        _unansweredUrl == requestUri || _frameNavigations.ContainsKey(requestUri) || _navigations.Exists(navigation => navigation.Url == requestUri);

    /// <summary>
    /// A response arrived: record the classification of the document it
    /// belongs to, from its <c>Content-Security-Policy</c> values
    /// (<paramref name="policyValues"/>, or <c>null</c> when the response is
    /// not a document). The classification takes effect when the document
    /// commits (<see cref="ContentLoading"/>). A response dispatched after the
    /// commit is ignored: the event has no ordering guarantee, and nothing
    /// proves that a late response belongs to the committed document (issue
    /// #196).
    ///
    /// Several requests for the same URL can be in progress, and nothing tells
    /// their responses apart. A sandbox that one of the responses carries
    /// applies to every navigation to that URL, whatever their order. A
    /// response without one is evidence only when no other request can have
    /// caused it.
    /// </summary>
    public void Response(
        string requestUri, IEnumerable<KeyValuePair<string, string>> requestHeaders, IReadOnlyCollection<string>? policyValues)
    {
        RequestKind kind = KindOf(requestUri, requestHeaders);
        bool mayBeFrames = kind is RequestKind.Frame or RequestKind.Navigation && TakeFrameNavigation(requestUri);
        if (policyValues is null || kind is not (RequestKind.Document or RequestKind.Navigation)) return;

        List<Navigation> candidates = _navigations.FindAll(navigation => navigation.Url == requestUri);
        if (CspSandbox.Sandboxes(policyValues))
        {
            foreach (Navigation candidate in candidates) candidate.Sandboxed = true;
        }
        if (mayBeFrames) return;
        bool mayBeLate = _unansweredUrl == requestUri;
        if (mayBeLate) _unansweredUrl = null;
        candidates.RemoveAll(candidate => candidate.Answered);
        if (candidates.Count == 0) return;
        // Responses are counted against the oldest navigation first. It is
        // classified as plain only when the response cannot be the previous
        // document's late one, nor that of another navigation.
        candidates[0].Answered = true;
        if (candidates.Count == 1 && !mayBeLate) candidates[0].Sandboxed ??= false;
    }

    /// <summary>
    /// Whether the response may be that of an iframe's navigation: one to its
    /// URL has started and its response was not seen yet. Each response
    /// accounts for one iframe navigation.
    /// </summary>
    private bool TakeFrameNavigation(string requestUri)
    {
        if (!_frameNavigations.TryGetValue(requestUri, out int waiting)) return false;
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
    /// A top-level document committed, and the browser reported whether its
    /// origin is opaque (<c>Page.frameNavigated</c> of the DevTools Protocol,
    /// issue #290). It only ever makes a document opaque: a Runtime before 159
    /// derives the origin from the URL, so <c>false</c> is no evidence that
    /// the document is plain.
    ///
    /// The event normally comes just before <see cref="ContentLoading"/>, so
    /// it takes effect there and the document being left keeps its state. It
    /// has no navigation id: with one navigation in progress the latest event
    /// is its own, and with several an opaque origin applies to all of them.
    /// Without a navigation in progress the event is late, and belongs to the
    /// current document. It may also be late when a navigation is in progress
    /// and an event is still missing (<see cref="_missingReports"/>): an
    /// opaque origin then applies to the current document too, which would
    /// otherwise stay plain if that navigation is aborted. Returns whether the
    /// current document became opaque.
    /// </summary>
    public bool FrameNavigated(bool opaque)
    {
        bool mayBeLate = _missingReports > 0;
        if (mayBeLate) _missingReports--;
        foreach (Navigation navigation in _navigations)
        {
            navigation.Opaque = opaque || (navigation.Opaque && _navigations.Count > 1);
            navigation.Reported = !mayBeLate && _navigations.Count == 1;
        }
        // An unknown document has no origin to take away while the next one is
        // about to commit.
        bool applies = _navigations.Count == 0 ? DocumentSandboxed != true : mayBeLate && DocumentSandboxed == false;
        if (!opaque || !applies) return false;
        DocumentSandboxed = true;
        return true;
    }

    /// <summary>
    /// The document of navigation <paramref name="id"/> begins loading
    /// (<c>ContentLoading</c>, raised before any of its content loads): it
    /// takes the classification of its own navigation, and is opaque when the
    /// browser said so (<see cref="FrameNavigated"/>). Without either it is
    /// unknown for its whole life: the previous document's classification does
    /// not carry over to it, and cannot authorize it (issue #196). A newer
    /// navigation that already started stays tracked.
    /// </summary>
    public void ContentLoading(ulong id)
    {
        int index = _navigations.FindIndex(navigation => navigation.Id == id);
        Navigation? committed = index < 0 ? null : _navigations[index];
        DocumentSandboxed = committed is { Opaque: true } ? true : committed?.Sandboxed;
        if (committed is not { Reported: true }) _missingReports++;
        _unansweredUrl = committed is { Answered: false } ? committed.Url : null;
        // An older navigation cannot commit any more.
        _navigations.RemoveRange(0, index + 1);
        // The iframes went away with the document they were in.
        _frameNavigations.Clear();
    }
}
