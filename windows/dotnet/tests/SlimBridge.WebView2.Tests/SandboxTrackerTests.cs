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
        tracker.NavigationStarting(1, "https://app.example/sandboxed.html");
        // The response arrives before the commit: it is only pending, the
        // state still is the committed document's — none yet, so unknown.
        tracker.Response("https://app.example/sandboxed.html", Navigation, Sandboxing);
        Assert.Null(tracker.DocumentSandboxed);
        tracker.ContentLoading(1);
        Assert.True(tracker.DocumentSandboxed);
    }

    [Fact]
    public void ANavigationLeavesTheCommittedDocumentsStateUntilItCommits()
    {
        SandboxTracker tracker = new();
        // A sandboxed document is committed.
        tracker.NavigationStarting(1, "https://app.example/sandboxed.html");
        tracker.Response("https://app.example/sandboxed.html", Navigation, Sandboxing);
        tracker.ContentLoading(1);
        Assert.True(tracker.DocumentSandboxed);

        // A navigation to a plain page begins: while it is in flight, the
        // document being left keeps its own state.
        tracker.NavigationStarting(2, "https://app.example/plain.html");
        tracker.Response("https://app.example/plain.html", Navigation, NotSandboxing);
        Assert.True(tracker.DocumentSandboxed);
        tracker.ContentLoading(2);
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
        tracker.NavigationStarting(1, "https://app.example/document.html");
        // The committed document's classification is unknown: the response
        // was not seen before the commit.
        tracker.ContentLoading(1);
        Assert.Null(tracker.DocumentSandboxed);
        // The response arrives after the commit: it is ignored, in both
        // directions — it opens no access, and it closes none either.
        tracker.Response("https://app.example/document.html", Navigation, NotSandboxing);
        Assert.Null(tracker.DocumentSandboxed);
        tracker.Response("https://app.example/document.html", Navigation, Sandboxing);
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
        tracker.NavigationStarting(1, "https://app.example/sandboxed.html");
        tracker.Response("https://app.example/sandboxed.html", Navigation, Sandboxing);
        tracker.ContentLoading(1);
        Assert.True(tracker.DocumentSandboxed);

        tracker.NavigationStarting(2, "https://app.example/plain.html");
        tracker.ContentLoading(2);
        Assert.Null(tracker.DocumentSandboxed);
        // The delayed response arrives after the commit: ignored — the
        // document stays unknown, and exact-origin access stays closed.
        tracker.Response("https://app.example/plain.html", Navigation, NotSandboxing);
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
        tracker.NavigationStarting(1, "https://app.example/plain.html");
        tracker.Response("https://app.example/plain.html", Navigation, NotSandboxing);
        tracker.ContentLoading(1);
        Assert.False(tracker.DocumentSandboxed);

        tracker.NavigationStarting(2, "https://app.example/sandboxed.html");
        tracker.ContentLoading(2);
        Assert.Null(tracker.DocumentSandboxed);
        // A response that never arrives changes nothing; the next navigation's
        // commit starts over from unknown.
        tracker.NavigationStarting(3, "https://app.example/other.html");
        tracker.ContentLoading(3);
        Assert.Null(tracker.DocumentSandboxed);
    }

    [Fact]
    public void ARedirectHopDoesNotClassifyTheFinalDocument()
    {
        SandboxTracker tracker = new();
        // Each redirect hop raises NavigationStarting again with the same
        // navigation id: a response seen for an earlier hop is not the
        // document's, and the next hop's response is.
        tracker.NavigationStarting(1, "https://app.example/redirect");
        tracker.Response("https://app.example/redirect", Navigation, Sandboxing);
        tracker.NavigationStarting(1, "https://app.example/final.html");
        tracker.Response("https://app.example/final.html", Navigation, NotSandboxing);
        tracker.ContentLoading(1);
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
        tracker.NavigationStarting(1, "https://app.example/document.html");
        tracker.Response("https://app.example/document.html", Navigation, firstSandboxes ? Sandboxing : NotSandboxing);
        tracker.Response("https://app.example/document.html", Navigation, secondSandboxes ? Sandboxing : NotSandboxing);
        tracker.ContentLoading(1);
        Assert.True(tracker.DocumentSandboxed);

        // The restriction ends with its navigation.
        tracker.NavigationStarting(2, "https://app.example/document.html");
        tracker.Response("https://app.example/document.html", Navigation, NotSandboxing);
        tracker.ContentLoading(2);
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
        tracker.NavigationStarting(1, "https://app.example/document.html");
        tracker.Response("https://app.example/document.html", RequestHeaders(requestHeaders), NotSandboxing);
        tracker.ContentLoading(1);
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
        tracker.NavigationStarting(1, "https://app.example/document.html");
        tracker.Response("https://app.example/document.html", RequestHeaders(requestHeaders), NotSandboxing);
        tracker.ContentLoading(1);
        Assert.Null(tracker.DocumentSandboxed);
    }

    /// <summary>A response to a request with <paramref name="requestHeaders"/>.</summary>
    private static void Respond(SandboxTracker tracker, string url, string requestHeaders, string[] policies) =>
        tracker.Response(url, RequestHeaders(requestHeaders), policies);

    [Fact]
    public void AnIframesResponseIsNoEvidenceThatTheDocumentIsPlain()
    {
        // Without Sec-Fetch headers, an iframe's request looks like the
        // document's. The iframe's response alone leaves the document unknown.
        const string Url = "https://app.example/document.html";
        SandboxTracker tracker = new();
        tracker.FrameNavigationStarting(Url + "#part");
        tracker.NavigationStarting(1, Url);
        Respond(tracker, Url, "Upgrade-Insecure-Requests: 1", NotSandboxing);
        tracker.ContentLoading(1);
        Assert.Null(tracker.DocumentSandboxed);

        // The document's own response was not seen, so the next one may be
        // its late response. After that, a navigation is classified again.
        tracker.NavigationStarting(2, Url);
        Respond(tracker, Url, "Upgrade-Insecure-Requests: 1", NotSandboxing);
        tracker.ContentLoading(2);
        Assert.Null(tracker.DocumentSandboxed);
        tracker.NavigationStarting(3, Url);
        Respond(tracker, Url, "Upgrade-Insecure-Requests: 1", NotSandboxing);
        tracker.ContentLoading(3);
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
        tracker.NavigationStarting(1, Url);
        Respond(tracker, Url, "Upgrade-Insecure-Requests: 1", firstSandboxes ? Sandboxing : NotSandboxing);
        Respond(tracker, Url, "Upgrade-Insecure-Requests: 1", secondSandboxes ? Sandboxing : NotSandboxing);
        tracker.ContentLoading(1);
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
        tracker.NavigationStarting(1, Url);
        Respond(tracker, Url, "Upgrade-Insecure-Requests: 1", NotSandboxing);
        tracker.ContentLoading(1);
        Assert.False(tracker.DocumentSandboxed);
    }

    [Theory]
    [InlineData(true, false)]
    [InlineData(false, true)]
    public void ACommitTakesTheClassificationOfItsOwnNavigation(bool firstSandboxes, bool secondSandboxes)
    {
        // The order WebView2 raises when a navigation starts just before the
        // previous one commits (Runtime 159).
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, "https://app.example/first.html");
        Respond(tracker, "https://app.example/first.html", "Sec-Fetch-Dest: document", firstSandboxes ? Sandboxing : NotSandboxing);
        tracker.NavigationStarting(2, "https://app.example/second.html");
        tracker.ContentLoading(1);
        Assert.Equal(firstSandboxes, tracker.DocumentSandboxed);
        Respond(tracker, "https://app.example/second.html", "Sec-Fetch-Dest: document", secondSandboxes ? Sandboxing : NotSandboxing);
        Assert.False(tracker.NavigationCompleted(1, succeeded: true));
        Assert.Equal(firstSandboxes, tracker.DocumentSandboxed);
        tracker.ContentLoading(2);
        Assert.Equal(secondSandboxes, tracker.DocumentSandboxed);
    }

    [Fact]
    public void AResponseThatMayBelongToAnotherNavigationLeavesTheDocumentUnknown()
    {
        // Two navigations to the same URL wait for a response, and one
        // arrives: it may be the older one's.
        const string Url = "https://app.example/document.html";
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, Url);
        tracker.NavigationStarting(2, Url);
        Respond(tracker, Url, "Sec-Fetch-Dest: document", NotSandboxing);
        tracker.ContentLoading(2);
        Assert.Null(tracker.DocumentSandboxed);
    }

    [Theory]
    [InlineData(false, false, false)]
    [InlineData(true, false, true)]
    [InlineData(false, true, true)]
    public void OverlappingNavigationsToTheSameUrlAreClassifiedWhenBothResponsesAreSeen(
        bool firstSandboxes, bool secondSandboxes, bool expected)
    {
        const string Url = "https://app.example/document.html";
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, Url);
        tracker.NavigationStarting(2, Url);
        Respond(tracker, Url, "Sec-Fetch-Dest: document", firstSandboxes ? Sandboxing : NotSandboxing);
        Respond(tracker, Url, "Sec-Fetch-Dest: document", secondSandboxes ? Sandboxing : NotSandboxing);
        tracker.ContentLoading(2);
        Assert.Equal(expected, tracker.DocumentSandboxed);
    }

    [Fact]
    public void ThePreviousDocumentsLateResponseDoesNotClassifyTheNextOne()
    {
        // A document commits without its response, and the page is reloaded:
        // the response that arrives next may be the previous document's.
        const string Url = "https://app.example/document.html";
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, Url);
        tracker.ContentLoading(1);
        tracker.NavigationStarting(2, Url);
        Respond(tracker, Url, "Sec-Fetch-Dest: document", NotSandboxing);
        tracker.ContentLoading(2);
        Assert.Null(tracker.DocumentSandboxed);

        // It was accounted for: the next reload recovers.
        tracker.NavigationStarting(3, Url);
        Respond(tracker, Url, "Sec-Fetch-Dest: document", NotSandboxing);
        tracker.ContentLoading(3);
        Assert.False(tracker.DocumentSandboxed);
    }

    [Fact]
    public void ALateResponseSeenBeforeTheNextNavigationDoesNotAffectIt()
    {
        const string Url = "https://app.example/document.html";
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, Url);
        tracker.ContentLoading(1);
        Assert.True(tracker.IsTrackedUrl(Url));
        Respond(tracker, Url, "Sec-Fetch-Dest: document", NotSandboxing);
        Assert.Null(tracker.DocumentSandboxed);
        tracker.NavigationStarting(2, Url);
        Respond(tracker, Url, "Sec-Fetch-Dest: document", NotSandboxing);
        tracker.ContentLoading(2);
        Assert.False(tracker.DocumentSandboxed);
    }

    [Fact]
    public void AnAbortedNavigationDoesNotKeepTheNextOneFromBeingClassified()
    {
        const string Url = "https://app.example/document.html";
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, Url);
        Assert.False(tracker.NavigationCompleted(1, succeeded: false));
        tracker.NavigationStarting(2, Url);
        Respond(tracker, Url, "Sec-Fetch-Dest: document", NotSandboxing);
        tracker.ContentLoading(2);
        Assert.False(tracker.DocumentSandboxed);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ARestoredPageDoesNotInheritTheClassificationOfThePageBefore(bool restored)
    {
        // A restore that raises no ContentLoading. A download or an aborted
        // navigation raises none either, but fails, and the current document
        // stays.
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, "https://app.example/plain.html");
        Respond(tracker, "https://app.example/plain.html", "Sec-Fetch-Dest: document", NotSandboxing);
        tracker.ContentLoading(1);
        tracker.NavigationStarting(2, "https://app.example/sandboxed.html");
        Assert.Equal(restored, tracker.NavigationCompleted(2, succeeded: restored));
        Assert.Equal(restored ? null : false, tracker.DocumentSandboxed);
    }

    // The origin the browser reports (issue #290)

    private const string DocumentUrl = "https://app.example/document.html";

    [Theory]
    [InlineData("plain", true, true)]
    [InlineData("plain", false, false)]
    [InlineData("sandboxed", true, true)]
    [InlineData("sandboxed", false, true)]
    [InlineData("none", true, true)]
    [InlineData("none", false, null)]
    public void AReportedOriginOnlyEverMakesADocumentOpaque(string response, bool opaque, bool? expected)
    {
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, DocumentUrl);
        if (response != "none")
            Respond(tracker, DocumentUrl, "Sec-Fetch-Dest: document", response == "plain" ? NotSandboxing : Sandboxing);
        Assert.False(tracker.FrameNavigated(opaque));
        tracker.ContentLoading(1);
        Assert.Equal(expected, tracker.DocumentSandboxed);
    }

    [Fact]
    public void AReportedOriginTakesEffectAtTheCommit()
    {
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, DocumentUrl);
        Respond(tracker, DocumentUrl, "Sec-Fetch-Dest: document", NotSandboxing);
        tracker.FrameNavigated(false);
        tracker.ContentLoading(1);
        tracker.NavigationStarting(2, DocumentUrl);
        Respond(tracker, DocumentUrl, "Sec-Fetch-Dest: document", NotSandboxing);
        // The document being left keeps its state until the next one commits.
        Assert.False(tracker.FrameNavigated(true));
        Assert.False(tracker.DocumentSandboxed);
        tracker.ContentLoading(2);
        Assert.True(tracker.DocumentSandboxed);
        // The next document does not inherit it.
        tracker.NavigationStarting(3, DocumentUrl);
        Respond(tracker, DocumentUrl, "Sec-Fetch-Dest: document", NotSandboxing);
        tracker.FrameNavigated(false);
        tracker.ContentLoading(3);
        Assert.False(tracker.DocumentSandboxed);
    }

    [Fact]
    public void ALateReportAppliesToTheCurrentDocument()
    {
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, DocumentUrl);
        Respond(tracker, DocumentUrl, "Sec-Fetch-Dest: document", NotSandboxing);
        tracker.ContentLoading(1);
        Assert.False(tracker.FrameNavigated(false));
        Assert.False(tracker.DocumentSandboxed);
        Assert.True(tracker.FrameNavigated(true));
        Assert.True(tracker.DocumentSandboxed);
        // Reported once, and never taken back.
        Assert.False(tracker.FrameNavigated(true));
        Assert.False(tracker.FrameNavigated(false));
        Assert.True(tracker.DocumentSandboxed);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ALateReportDuringTheNextNavigationAppliesToTheCurrentDocumentToo(bool aborted)
    {
        // The document commits before its report, and the next navigation
        // starts before the report arrives.
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, DocumentUrl);
        Respond(tracker, DocumentUrl, "Sec-Fetch-Dest: document", NotSandboxing);
        tracker.ContentLoading(1);
        tracker.NavigationStarting(2, "https://app.example/next.html");
        Assert.True(tracker.FrameNavigated(true));
        Assert.True(tracker.DocumentSandboxed);
        if (aborted)
        {
            Assert.False(tracker.NavigationCompleted(2, succeeded: false));
            Assert.True(tracker.DocumentSandboxed);
            return;
        }
        // The next document's own report replaces the late one.
        Respond(tracker, "https://app.example/next.html", "Sec-Fetch-Dest: document", NotSandboxing);
        Assert.False(tracker.FrameNavigated(false));
        tracker.ContentLoading(2);
        Assert.False(tracker.DocumentSandboxed);
    }

    [Fact]
    public void ALateReportAfterAnotherLateOneAppliesToItsDocument()
    {
        // Every report comes after its document's commit. The first one may
        // also have been the second document's, so that one still counts as
        // not reported.
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, DocumentUrl);
        Respond(tracker, DocumentUrl, "Sec-Fetch-Dest: document", NotSandboxing);
        tracker.ContentLoading(1);
        tracker.NavigationStarting(2, DocumentUrl);
        Assert.False(tracker.FrameNavigated(false));
        Respond(tracker, DocumentUrl, "Sec-Fetch-Dest: document", NotSandboxing);
        tracker.ContentLoading(2);
        Assert.False(tracker.DocumentSandboxed);
        tracker.NavigationStarting(3, DocumentUrl);
        Assert.True(tracker.FrameNavigated(true));
        Assert.True(tracker.DocumentSandboxed);
    }

    [Theory]
    [InlineData(1)]
    [InlineData(2)]
    public void ALateReportOfAnEarlierDocumentDoesNotCountAsTheCurrentOnes(int earlier)
    {
        // Several documents commit before any report. The reports of the
        // earlier ones then arrive while the last one is current, and its own
        // arrives during a navigation that is aborted.
        SandboxTracker tracker = new();
        ulong id = 0;
        for (int i = 0; i <= earlier; i++)
        {
            tracker.NavigationStarting(++id, DocumentUrl);
            Respond(tracker, DocumentUrl, "Sec-Fetch-Dest: document", NotSandboxing);
            tracker.ContentLoading(id);
        }
        for (int i = 0; i < earlier; i++) Assert.False(tracker.FrameNavigated(false));
        Assert.False(tracker.DocumentSandboxed);
        tracker.NavigationStarting(++id, "https://app.example/aborted.html");
        Assert.True(tracker.FrameNavigated(true));
        Assert.False(tracker.NavigationCompleted(id, succeeded: false));
        Assert.True(tracker.DocumentSandboxed);
    }

    [Fact]
    public void AReportDuringSeveralNavigationsAppliesToAllOfThem()
    {
        // The event has no navigation id, so the opaque origin wins until
        // only one navigation is left.
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, DocumentUrl);
        tracker.NavigationStarting(2, DocumentUrl);
        Respond(tracker, DocumentUrl, "Sec-Fetch-Dest: document", NotSandboxing);
        Respond(tracker, DocumentUrl, "Sec-Fetch-Dest: document", NotSandboxing);
        tracker.FrameNavigated(true);
        tracker.FrameNavigated(false);
        tracker.ContentLoading(1);
        Assert.True(tracker.DocumentSandboxed);
        tracker.FrameNavigated(false);
        tracker.ContentLoading(2);
        Assert.NotEqual(true, tracker.DocumentSandboxed);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ARestoreThatRaisesContentLoadingIsNeverPlain(bool opaque)
    {
        // The order measured on Runtime 159: ContentLoading, then
        // NavigationCompleted, then the event, and no response.
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, DocumentUrl);
        Respond(tracker, DocumentUrl, "Sec-Fetch-Dest: document", NotSandboxing);
        tracker.ContentLoading(1);
        tracker.NavigationStarting(2, "https://app.example/restored.html");
        tracker.ContentLoading(2);
        Assert.Null(tracker.DocumentSandboxed);
        Assert.False(tracker.NavigationCompleted(2, succeeded: true));
        Assert.Equal(opaque, tracker.FrameNavigated(opaque));
        Assert.Equal(opaque ? true : null, tracker.DocumentSandboxed);
    }

    [Fact]
    public void ACommitOfANavigationThatWasNotSeenIsUnknown()
    {
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, "https://app.example/document.html");
        Respond(tracker, "https://app.example/document.html", "Sec-Fetch-Dest: document", NotSandboxing);
        tracker.ContentLoading(1);
        Assert.False(tracker.DocumentSandboxed);
        tracker.ContentLoading(2);
        Assert.Null(tracker.DocumentSandboxed);
    }

    [Fact]
    public void AFragmentIsNotPartOfTheTrackedUrl()
    {
        // The navigation reports the fragment; the request does not have one.
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, "https://app.example/document.html#/route");
        Assert.True(tracker.IsTrackedUrl("https://app.example/document.html"));
        Assert.False(tracker.IsTrackedUrl("https://app.example/other.html"));
    }

    [Fact]
    public void OnlyTheTrackedUrlsResponseIsAccepted()
    {
        SandboxTracker tracker = new();
        tracker.NavigationStarting(1, "https://app.example/document.html");
        Assert.False(tracker.IsTrackedUrl("https://app.example/image.png"));
        Assert.True(tracker.IsTrackedUrl("https://app.example/document.html"));

        // Between navigations there is nothing to track, and a response that
        // arrives without a tracked navigation changes nothing: the document
        // (unknown, like the initial one's) stays as it is.
        SandboxTracker idle = new();
        Assert.False(idle.IsTrackedUrl("https://app.example/document.html"));
        idle.Response("https://app.example/document.html", Navigation, Sandboxing);
        Assert.Null(idle.DocumentSandboxed);
    }
}