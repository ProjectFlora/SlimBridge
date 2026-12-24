using ProjectFlora.SlimBridge.WebView2;
using Xunit;

namespace SlimBridge.WebView2.Tests;

/// <summary>
/// The sandbox state machine of the adapter (issue #196): the classification
/// of a document's response is tracked separately from the state of the
/// committed document, because WebView2 raises the response event with no
/// ordering guarantee against the other navigation events.
/// </summary>
public class SandboxTrackerTests
{
    private static readonly string[] Sandboxing = { "sandbox" };
    private static readonly string[] NotSandboxing = { "default-src 'none'" };

    [Fact]
    public void TheClassificationTakesEffectWhenTheDocumentCommits()
    {
        SandboxTracker tracker = new();
        tracker.NavigationStarting("https://app.example/sandboxed.html");
        // The response arrives before the commit: it is only pending, the
        // state still is the committed document's.
        tracker.DocumentResponse(Sandboxing);
        Assert.False(tracker.DocumentSandboxed);
        tracker.ContentLoading();
        Assert.True(tracker.DocumentSandboxed);
    }

    [Fact]
    public void ANavigationLeavesTheCommittedDocumentsStateUntilItCommits()
    {
        SandboxTracker tracker = new();
        // A sandboxed document is committed.
        tracker.NavigationStarting("https://app.example/sandboxed.html");
        tracker.DocumentResponse(Sandboxing);
        tracker.ContentLoading();
        Assert.True(tracker.DocumentSandboxed);

        // A navigation to a plain page begins: while it is in flight, the
        // document being left keeps its own state.
        tracker.NavigationStarting("https://app.example/plain.html");
        tracker.DocumentResponse(NotSandboxing);
        Assert.True(tracker.DocumentSandboxed);
        tracker.ContentLoading();
        Assert.False(tracker.DocumentSandboxed);
    }

    [Fact]
    public void AResponseDispatchedAfterTheCommitIsAppliedAtOnce()
    {
        // WebResourceResponseReceived has no ordering guarantee: the document
        // commits before its response is dispatched.
        SandboxTracker tracker = new();
        tracker.NavigationStarting("https://app.example/sandboxed.html");
        tracker.ContentLoading();
        Assert.False(tracker.DocumentSandboxed);
        // The response arrives after the commit: it takes effect at once.
        tracker.DocumentResponse(Sandboxing);
        Assert.True(tracker.DocumentSandboxed);
        // Tracking ends: a later fetch of the same URL does not change it.
        tracker.DocumentResponse(NotSandboxing);
        Assert.True(tracker.DocumentSandboxed);
    }

    [Fact]
    public void ACommitWithoutAResponseUpdatesWhenTheResponseArrives()
    {
        // The scenario the response event's missing ordering guarantee allows:
        // a plain page commits after a sandboxed one and keeps its state until
        // the delayed response arrives, then updates to it.
        SandboxTracker tracker = new();
        tracker.NavigationStarting("https://app.example/sandboxed.html");
        tracker.DocumentResponse(Sandboxing);
        tracker.ContentLoading();
        Assert.True(tracker.DocumentSandboxed);

        tracker.NavigationStarting("https://app.example/plain.html");
        tracker.ContentLoading();
        Assert.True(tracker.DocumentSandboxed);
        tracker.DocumentResponse(NotSandboxing);
        Assert.False(tracker.DocumentSandboxed);
    }

    [Fact]
    public void ACommitWithoutAResponseKeepsTheCommittedState()
    {
        // A response the bridge is not told about — a service worker's, a
        // cache hit — never arrives: the state keeps the committed document's,
        // the documented gap in windows/README.md.
        SandboxTracker tracker = new();
        tracker.NavigationStarting("https://app.example/plain.html");
        tracker.ContentLoading();
        Assert.False(tracker.DocumentSandboxed);

        tracker.NavigationStarting("https://app.example/sandboxed.html");
        tracker.ContentLoading();
        Assert.False(tracker.DocumentSandboxed);
    }

    [Fact]
    public void ARedirectHopDoesNotClassifyTheFinalDocument()
    {
        SandboxTracker tracker = new();
        // Each redirect hop raises NavigationStarting again with the same
        // navigation id: a response seen for an earlier hop is not the
        // document's, and the next hop's response is.
        tracker.NavigationStarting("https://app.example/redirect");
        tracker.DocumentResponse(Sandboxing);
        tracker.NavigationStarting("https://app.example/final.html");
        tracker.DocumentResponse(NotSandboxing);
        tracker.ContentLoading();
        Assert.False(tracker.DocumentSandboxed);
    }

    [Fact]
    public void OnlyTheTrackedUrlsResponseIsAccepted()
    {
        SandboxTracker tracker = new();
        tracker.NavigationStarting("https://app.example/document.html");
        Assert.False(tracker.IsTrackedUrl("https://app.example/image.png"));
        Assert.True(tracker.IsTrackedUrl("https://app.example/document.html"));

        // Between navigations there is nothing to track, and a response that
        // arrives without a tracked navigation changes nothing.
        SandboxTracker idle = new();
        Assert.False(idle.IsTrackedUrl("https://app.example/document.html"));
        idle.DocumentResponse(Sandboxing);
        Assert.False(idle.DocumentSandboxed);
    }
}