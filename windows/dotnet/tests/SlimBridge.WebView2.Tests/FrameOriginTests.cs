using ProjectFlora.SlimBridge.WebView2;
using Xunit;

namespace SlimBridge.WebView2.Tests;

/// <summary>Reading <c>Page.frameNavigated</c> events (issue #290).</summary>
public class FrameOriginTests
{
    [Theory]
    [InlineData("""{"frame":{"id":"A","securityOrigin":"://"},"type":"Navigation"}""", true)]
    [InlineData("""{"frame":{"id":"A","securityOrigin":"null"}}""", true)]
    [InlineData("""{"frame":{"id":"A","securityOrigin":"https://app.example"}}""", false)]
    [InlineData("""{"frame":{"id":"A","securityOrigin":"file://"}}""", false)]
    public void TheTopLevelDocumentsOriginIsRead(string json, bool expected) =>
        Assert.Equal(expected, FrameOrigin.IsOpaque(json));

    [Theory]
    [InlineData("""{"frame":{"id":"B","parentId":"A","securityOrigin":"://"}}""")]
    [InlineData("""{"frame":{"id":"A"}}""")]
    [InlineData("""{"frame":{"id":"A","securityOrigin":null}}""")]
    [InlineData("""{"frame":"A"}""")]
    [InlineData("{}")]
    [InlineData("[]")]
    [InlineData("")]
    public void AnIframesOrAnUnexpectedEventTellsNothing(string json) => Assert.Null(FrameOrigin.IsOpaque(json));
}
