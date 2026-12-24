using ProjectFlora.SlimBridge.WebView2;
using Xunit;

namespace SlimBridge.WebView2.Tests;

/// <summary>
/// The CSP sandbox check of the adapter (issue #196): which
/// <c>Content-Security-Policy</c> header values sandbox a top-level document
/// into an opaque origin.
/// </summary>
public class CspSandboxTests
{
    [Theory]
    // The directive alone sandboxes with no token.
    [InlineData("sandbox")]
    // allow-scripts runs scripts, but the origin stays opaque without
    // allow-same-origin.
    [InlineData("sandbox allow-scripts")]
    [InlineData("sandbox allow-scripts allow-forms allow-popups")]
    // Directives of one policy are separated by ";".
    [InlineData("default-src 'none'; sandbox")]
    [InlineData("script-src 'self'; sandbox allow-scripts; frame-ancestors 'none'")]
    // Directive names and tokens are case-insensitive.
    [InlineData("SANDBOX")]
    [InlineData("Sandbox Allow-Scripts")]
    // Whitespace around the directive is not significant.
    [InlineData("  sandbox  ")]
    [InlineData("sandbox\tallow-scripts")]
    public void ADocumentWithoutAllowSameOriginIsSandboxed(string headerValue) =>
        Assert.True(CspSandbox.Sandboxes(new[] { headerValue }));

    [Theory]
    // allow-same-origin keeps the document's own origin.
    [InlineData("sandbox allow-same-origin")]
    [InlineData("sandbox allow-scripts allow-same-origin")]
    [InlineData("SANDBOX ALLOW-SAME-ORIGIN")]
    // No sandbox directive at all.
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("default-src 'none'; script-src 'self'")]
    // "sandbox" only as part of another name or token.
    [InlineData("sandboxfoo")]
    [InlineData("default-src sandbox")]
    [InlineData("report-uri /sandbox")]
    public void APolicyThatDoesNotSandboxIntoAnOpaqueOriginIsNotSandboxed(string headerValue) =>
        Assert.False(CspSandbox.Sandboxes(new[] { headerValue }));

    [Fact]
    public void EmptyHeaderValuesDoNotSandbox()
    {
        Assert.False(CspSandbox.Sandboxes(Array.Empty<string?>()));
        Assert.False(CspSandbox.Sandboxes(new string?[] { null, "", "  " }));
    }

    [Fact]
    public void SeveralHeadersApplyAsTheMostRestrictivePolicy()
    {
        // One sandboxing header is enough, whatever order they come in.
        Assert.True(CspSandbox.Sandboxes(new[] { "sandbox allow-scripts allow-same-origin", "sandbox" }));
        Assert.True(CspSandbox.Sandboxes(new[] { "sandbox", "sandbox allow-scripts allow-same-origin" }));
        // None sandboxing: not opaque.
        Assert.False(CspSandbox.Sandboxes(new[]
        {
            "default-src 'none'",
            "sandbox allow-scripts allow-same-origin",
        }));
    }

    [Fact]
    public void ADuplicatedSandboxDirectiveFailsClosed()
    {
        // The first directive sandboxes without allow-same-origin; a later
        // one that carries the token does not undo it.
        Assert.True(CspSandbox.Sandboxes(new[] { "sandbox; sandbox allow-same-origin" }));
    }
}