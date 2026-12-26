using ProjectFlora.SlimBridge.WebView2;
using Xunit;

namespace SlimBridge.WebView2.Tests;

/// <summary>
/// The sandbox state machine of the adapter (issue #196): the classification
/// of a document's response is tracked separately from the state of the
/// committed document, because WebView2 raises the response event with no
/// ordering guarantee against the other navigation events. A response
/// dispatched after the commit never classifies the document, and a document
/// that committed before the attach is unknown until the next observed
/// navigation.
/// </summary>
public class SandboxTrackerTests
{
    private static readonly string[] Sandboxing = { "sandbox" };
    private static readonly string[] NotSandboxing = { "default-src 'none'" };

    private static readonly KeyValuePair<string, string>[] Navigation = RequestHeaders("Sec-Fetch-Dest: document");

    /// <summary>Request headers written as <c>name: value</c>, separated by <c>|</c>.</summary>
    private static KeyValuePair<string, string>[] RequestHeaders(string headers) =>
        headers.Split('|', StringSplitOptions.RemoveEmptyEntries)
            .Select(header => header.Split(": "))
            .Select(parts => KeyValuePair.Create(parts[0], parts[1]))
            .ToArray();

    [Fact]
    public void AFreshTrackerTreatsTheCommittedDocumentAsUnknown()
    {
        // The document that committed before the bridge attached — the
        // initial document has none the tracker could see either: no
        // navigation to wait on, and WebView2 offers no API to classify a
        // document after the fact, so it is unknown, judged by no origin,
        // until the next observed navigation classifies its own document
        // (issue #196, decision).
        SandboxTracker tracker = new();
        Assert.Null(tracker.DocumentSandboxed);
    }

    [Fact]
    public void TheClassificationTakesEffectWhenTheDocumentCommits()
    {
        SandboxTracker tracker = new();
        tracker.NavigationStarting("https://app.example/sandboxed.html");
        // The response arrives before the commit: it is only pending, the
        // state still is the committed document's — none yet, so unknown.
        tracker.DocumentResponse(Navigation, Sandboxing);
        Assert.Null(tracker.DocumentSandboxed);
        tracker.ContentLoading();
        Assert.True(tracker.DocumentSandboxed);
    }

    [Fact]
    public void ANavigationLeavesTheCommittedDocumentsStateUntilItCommits()
    {
        SandboxTracker tracker = new();
        // A sandboxed document is committed.
        tracker.NavigationStarting("https://app.example/sandboxed.html");
        tracker.DocumentResponse(Navigation, Sandboxing);
        tracker.ContentLoading();
        Assert.True(tracker.DocumentSandboxed);

        // A navigation to a plain page begins: while it is in flight, the
        // document being left keeps its own state.
        tracker.NavigationStarting("https://app.example/plain.html");
        tracker.DocumentResponse(Navigation, NotSandboxing);
        Assert.True(tracker.DocumentSandboxed);
        tracker.ContentLoading();
        Assert.False(tracker.DocumentSandboxed);
    }

    [Fact]
    public void AResponseDispatchedAfterTheCommitIsIgnored()
    {
        // WebResourceResponseReceived has no ordering guarantee: the document
        // commits before its response is dispatched. The response can no
        // longer classify the document — the API offers no evidence that it
        // belongs to the top-level navigation, and a same-URL fetch or
        // prefetch would otherwise classify the committed document — so the
        // document stays unknown for its life (issue #196, decision).
        SandboxTracker tracker = new();
        tracker.NavigationStarting("https://app.example/document.html");
        // The committed document's classification is unknown: the response
        // was not seen before the commit.
        tracker.ContentLoading();
        Assert.Null(tracker.DocumentSandboxed);
        // The response arrives after the commit: it is ignored, in both
        // directions — it opens no access, and it closes none either.
        tracker.DocumentResponse(Navigation, NotSandboxing);
        Assert.Null(tracker.DocumentSandboxed);
        tracker.DocumentResponse(Navigation, Sandboxing);
        Assert.Null(tracker.DocumentSandboxed);
    }

    [Fact]
    public void ACommitWithoutAResponseStaysUnknownWhenTheResponseArrivesLate()
    {
        // The scenario the response event's missing ordering guarantee allows:
        // a plain page commits after a sandboxed one, and its response is
        // dispatched late. The sandboxed document's state does not authorize
        // it, and the late response cannot classify it: the document stays
        // unknown for its life, like one whose response never arrives.
        SandboxTracker tracker = new();
        tracker.NavigationStarting("https://app.example/sandboxed.html");
        tracker.DocumentResponse(Navigation, Sandboxing);
        tracker.ContentLoading();
        Assert.True(tracker.DocumentSandboxed);

        tracker.NavigationStarting("https://app.example/plain.html");
        tracker.ContentLoading();
        Assert.Null(tracker.DocumentSandboxed);
        // The delayed response arrives after the commit: ignored — the
        // document stays unknown, and exact-origin access stays closed.
        tracker.DocumentResponse(Navigation, NotSandboxing);
        Assert.Null(tracker.DocumentSandboxed);
    }

    [Fact]
    public void ACommitWithoutAResponseLeavesTheDocumentUnknownForItsWholeLife()
    {
        // A document that commits without its response being seen is unknown,
        // fail-closed: it is not judged by the previous document's state, and
        // a response the bridge is never told about — a service worker's, a
        // cache hit — leaves it unknown for its whole life (the documented
        // gap in windows/README.md).
        SandboxTracker tracker = new();
        tracker.NavigationStarting("https://app.example/plain.html");
        tracker.DocumentResponse(Navigation, NotSandboxing);
        tracker.ContentLoading();
        Assert.False(tracker.DocumentSandboxed);

        tracker.NavigationStarting("https://app.example/sandboxed.html");
        tracker.ContentLoading();
        Assert.Null(tracker.DocumentSandboxed);
        // A response that never arrives changes nothing; the next navigation's
        // commit starts over from unknown.
        tracker.NavigationStarting("https://app.example/other.html");
        tracker.ContentLoading();
        Assert.Null(tracker.DocumentSandboxed);
    }

    [Fact]
    public void ARedirectHopDoesNotClassifyTheFinalDocument()
    {
        SandboxTracker tracker = new();
        // Each redirect hop raises NavigationStarting again with the same
        // navigation id: a response seen for an earlier hop is not the
        // document's, and the next hop's response is.
        tracker.NavigationStarting("https://app.example/redirect");
        tracker.DocumentResponse(Navigation, Sandboxing);
        tracker.NavigationStarting("https://app.example/final.html");
        tracker.DocumentResponse(Navigation, NotSandboxing);
        tracker.ContentLoading();
        Assert.False(tracker.DocumentSandboxed);
    }

    [Theory]
    [InlineData(true, false)]
    [InlineData(false, true)]
    public void ConflictingResponsesBeforeTheCommitKeepTheSandbox(bool firstSandboxes, bool secondSandboxes)
    {
        // The event also covers other resources, so a fetch of the same URL
        // can match the tracked navigation too. Nothing tells the two
        // responses apart: whatever their order, one that sandboxes wins.
        SandboxTracker tracker = new();
        tracker.NavigationStarting("https://app.example/document.html");
        tracker.DocumentResponse(Navigation, firstSandboxes ? Sandboxing : NotSandboxing);
        tracker.DocumentResponse(Navigation, secondSandboxes ? Sandboxing : NotSandboxing);
        tracker.ContentLoading();
        Assert.True(tracker.DocumentSandboxed);

        // The restriction ends with its navigation.
        tracker.NavigationStarting("https://app.example/document.html");
        tracker.DocumentResponse(Navigation, NotSandboxing);
        tracker.ContentLoading();
        Assert.False(tracker.DocumentSandboxed);
    }

    // The request headers below are what WebView2 reports (Runtime 159).
    // Virtual hosts, service workers, and plain HTTP carry no Sec-Fetch headers.
    [Theory]
    [InlineData("Sec-Fetch-Dest: document|Sec-Fetch-Mode: navigate|Upgrade-Insecure-Requests: 1")]
    [InlineData("sec-fetch-dest: document")]
    [InlineData("Upgrade-Insecure-Requests: 1")]
    [InlineData("Upgrade-Insecure-Requests: 1|Origin: https://app.example")] // form POST
    public void ANavigationsResponseClassifiesTheDocument(string requestHeaders)
    {
        SandboxTracker tracker = new();
        tracker.NavigationStarting("https://app.example/document.html");
        tracker.DocumentResponse(RequestHeaders(requestHeaders), NotSandboxing);
        tracker.ContentLoading();
        Assert.False(tracker.DocumentSandboxed);
    }

    [Theory]
    [InlineData("Sec-Fetch-Dest: empty|Sec-Fetch-Mode: cors|Upgrade-Insecure-Requests: 1")] // fetch, with a forged header
    [InlineData("Sec-Fetch-Dest: iframe|Sec-Fetch-Mode: navigate|Upgrade-Insecure-Requests: 1")]
    [InlineData("Sec-Fetch-Dest: empty|Sec-Purpose: prefetch")]
    [InlineData("Sec-Fetch-Dest: document|Sec-Purpose: prefetch;prerender")]
    [InlineData("")] // fetch on a virtual host
    [InlineData("Upgrade-Insecure-Requests: 1|Origin: https://other.example")] // forged by another origin
    [InlineData("Upgrade-Insecure-Requests: 1|Origin: null")] // forged by a sandboxed document
    public void AResponseToAnotherRequestLeavesTheDocumentUnknown(string requestHeaders)
    {
        // The document's own response is never reported, and another request
        // for the same URL is the only candidate: it is no evidence, so the
        // document stays unknown and exact-origin access stays closed.
        SandboxTracker tracker = new();
        tracker.NavigationStarting("https://app.example/document.html");
        tracker.DocumentResponse(RequestHeaders(requestHeaders), NotSandboxing);
        tracker.ContentLoading();
        Assert.Null(tracker.DocumentSandboxed);
    }

    /// <summary>Reports one response like the adapter does.</summary>
    private static void Respond(SandboxTracker tracker, string url, string requestHeaders, string[] policies)
    {
        KeyValuePair<string, string>[] headers = RequestHeaders(requestHeaders);
        bool mayBeFrames = tracker.TakeFrameResponse(url, headers);
        if (tracker.IsTrackedUrl(url)) tracker.DocumentResponse(headers, policies, mayBeFrames);
    }

    [Fact]
    public void AnIframesResponseIsNoEvidenceThatTheDocumentIsPlain()
    {
        // Without Sec-Fetch headers, an iframe's request looks like the
        // document's. The iframe's response alone leaves the document unknown.
        const string Url = "https://app.example/document.html";
        SandboxTracker tracker = new();
        tracker.FrameNavigationStarting(Url + "#part");
        tracker.NavigationStarting(Url);
        Respond(tracker, Url, "Upgrade-Insecure-Requests: 1", NotSandboxing);
        tracker.ContentLoading();
        Assert.Null(tracker.DocumentSandboxed);

        // The iframe went away with its document: the next one is classified.
        tracker.NavigationStarting(Url);
        Respond(tracker, Url, "Upgrade-Insecure-Requests: 1", NotSandboxing);
        tracker.ContentLoading();
        Assert.False(tracker.DocumentSandboxed);
    }

    [Theory]
    [InlineData(false, false, false)]
    [InlineData(true, false, true)]
    [InlineData(false, true, true)]
    public void TheDocumentIsClassifiedWhenTheIframesResponseIsSeenToo(bool firstSandboxes, bool secondSandboxes, bool expected)
    {
        // One response is the iframe's and the other is the document's. Both
        // plain: so is the document. Otherwise the sandbox wins.
        const string Url = "https://app.example/document.html";
        SandboxTracker tracker = new();
        tracker.FrameNavigationStarting(Url);
        tracker.NavigationStarting(Url);
        Respond(tracker, Url, "Upgrade-Insecure-Requests: 1", firstSandboxes ? Sandboxing : NotSandboxing);
        Respond(tracker, Url, "Upgrade-Insecure-Requests: 1", secondSandboxes ? Sandboxing : NotSandboxing);
        tracker.ContentLoading();
        Assert.Equal(expected, tracker.DocumentSandboxed);
    }

    [Theory]
    [InlineData("Upgrade-Insecure-Requests: 1")]
    [InlineData("Sec-Fetch-Dest: iframe")]
    public void AnIframeThatLoadedBeforeTheNavigationIsAccountedFor(string iframeHeaders)
    {
        const string Url = "https://app.example/document.html";
        SandboxTracker tracker = new();
        tracker.FrameNavigationStarting(Url);
        Respond(tracker, Url, "", NotSandboxing); // a fetch: not the iframe's
        Respond(tracker, Url, iframeHeaders, NotSandboxing);
        tracker.NavigationStarting(Url);
        Respond(tracker, Url, "Upgrade-Insecure-Requests: 1", NotSandboxing);
        tracker.ContentLoading();
        Assert.False(tracker.DocumentSandboxed);
    }

    [Fact]
    public void AFragmentIsNotPartOfTheTrackedUrl()
    {
        // The navigation reports the fragment; the request does not have one.
        SandboxTracker tracker = new();
        tracker.NavigationStarting("https://app.example/document.html#/route");
        Assert.True(tracker.IsTrackedUrl("https://app.example/document.html"));
        Assert.False(tracker.IsTrackedUrl("https://app.example/other.html"));
    }

    [Fact]
    public void OnlyTheTrackedUrlsResponseIsAccepted()
    {
        SandboxTracker tracker = new();
        tracker.NavigationStarting("https://app.example/document.html");
        Assert.False(tracker.IsTrackedUrl("https://app.example/image.png"));
        Assert.True(tracker.IsTrackedUrl("https://app.example/document.html"));

        // Between navigations there is nothing to track, and a response that
        // arrives without a tracked navigation changes nothing: the document
        // (unknown, like the initial one's) stays as it is.
        SandboxTracker idle = new();
        Assert.False(idle.IsTrackedUrl("https://app.example/document.html"));
        idle.DocumentResponse(Navigation, Sandboxing);
        Assert.Null(idle.DocumentSandboxed);
    }
}