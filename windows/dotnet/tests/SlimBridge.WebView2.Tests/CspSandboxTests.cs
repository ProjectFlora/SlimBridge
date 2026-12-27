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
        // The browser applies the first sandbox directive of a policy and
        // ignores later duplicates (CSP3): the first one sandboxes without
        // allow-same-origin, so the document is opaque.
        Assert.True(CspSandbox.Sandboxes(new[] { "sandbox; sandbox allow-same-origin" }));
    }

    [Fact]
    public void ADuplicatedSandboxDirectiveDoesNotUndoAllowSameOrigin()
    {
        // The first sandbox directive carries allow-same-origin; the ignored
        // duplicate that lacks it does not make the document opaque.
        Assert.False(CspSandbox.Sandboxes(new[] { "sandbox allow-same-origin; sandbox" }));
    }

    [Theory]
    // A header value is a comma-separated policy list, and every policy of it
    // applies as the most restrictive (CSP3): one sandbox policy without
    // allow-same-origin is enough, whatever position it has in the list.
    [InlineData("default-src 'none', sandbox")]
    [InlineData("sandbox, default-src 'none'")]
    [InlineData("sandbox, sandbox allow-same-origin")]
    [InlineData("sandbox allow-same-origin, sandbox")]
    [InlineData("sandbox allow-scripts, sandbox allow-same-origin")]
    [InlineData("sandbox allow-same-origin , sandbox")]
    public void ACommaSeparatedPolicyListWithABareSandboxPolicyIsSandboxed(string headerValue) =>
        Assert.True(CspSandbox.Sandboxes(new[] { headerValue }));

    [Theory]
    // No policy of the list sandboxes into an opaque origin.
    [InlineData("sandbox allow-same-origin, default-src 'none'")]
    [InlineData("sandbox allow-scripts allow-same-origin, script-src 'self'")]
    public void ACommaSeparatedPolicyListWithoutABareSandboxPolicyIsNotSandboxed(string headerValue) =>
        Assert.False(CspSandbox.Sandboxes(new[] { headerValue }));
}