using System.Collections.Concurrent;
using System.Text.Json;
using Microsoft.Web.WebView2.Core;
using ProjectFlora.SlimBridge;
using ProjectFlora.SlimBridge.WebView2;
using Xunit;

namespace SlimBridge.WebView2.Tests;

/// <summary>
/// The WebView2-backed integration tests of the adapter (plan for #42, step
/// 7): a real <see cref="CoreWebView2"/>, the injected shim, and calls from
/// the page over <c>window.chrome.webview</c>. They need Windows and the
/// WebView2 Runtime, so they run in the CI windows job.
/// </summary>
public class BridgeIntegrationTests : IClassFixture<WebView2Fixture>
{
    private readonly WebView2Fixture _fixture;

    public BridgeIntegrationTests(WebView2Fixture fixture) => _fixture = fixture;

    /// <summary>A bridge whose diagnostics the test can read.</summary>
    private sealed class TestBridge : IDisposable
    {
        public Bridge Bridge { get; }
        public ConcurrentQueue<Diagnostic> Diagnostics { get; } = new();

        public TestBridge() => Bridge = new Bridge(new Bridge.Options
        {
            OnDiagnostic = diagnostic => Diagnostics.Enqueue(diagnostic),
        });

        public void Dispose() => Bridge.Dispose();
    }

    [Fact]
    public async Task AJsCallReturnsTheHandlersResult()
    {
        using var test = new TestBridge();
        test.Bridge.Register("math.add", parameters => Task.FromResult<object?>(new
        {
            sum = parameters.GetProperty("a").GetInt32() + parameters.GetProperty("b").GetInt32(),
        }));
        await using TestWebView page = await _fixture.CreateWebViewAsync();
        CoreWebView2 webView = page.WebView;
        await test.Bridge.AttachAsync(webView);
        await _fixture.NavigateToTestPageAsync(webView);

        // The handshake completes on its own: the shim's hello is answered.
        Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

        await CallAsync(webView, "math.add", "{ a: 1, b: 2 }");
        Assert.Equal("\"{\\\"sum\\\":3}\"", await _fixture.PollAsync(webView, "window.__result"));
    }

    [Fact]
    public async Task AJsCallWithoutParamsSeesAnEmptyObject()
    {
        using var test = new TestBridge();
        test.Bridge.Register("device.ping", _ => Task.FromResult<object?>(new { pong = true }));
        await using TestWebView page = await _fixture.CreateWebViewAsync();
        CoreWebView2 webView = page.WebView;
        await test.Bridge.AttachAsync(webView);
        await _fixture.NavigateToTestPageAsync(webView);
        Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

        await CallAsync(webView, "device.ping");
        Assert.Equal("\"{\\\"pong\\\":true}\"", await _fixture.PollAsync(webView, "window.__result"));
    }

    [Fact]
    public async Task AThrownBridgeExceptionBecomesTheErrorsObject()
    {
        using var test = new TestBridge();
        test.Bridge.Register("device.getInfo", _ =>
            throw new BridgeException(1001, "Camera permission denied", new { permission = "camera" }));
        await using TestWebView page = await _fixture.CreateWebViewAsync();
        CoreWebView2 webView = page.WebView;
        await test.Bridge.AttachAsync(webView);
        await _fixture.NavigateToTestPageAsync(webView);
        Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

        await CallAsync(webView, "device.getInfo", errorScript:
            " error => { window.__result = JSON.stringify({ code: error.code, message: error.message, data: error.data ?? null }); });");
        string? result = await _fixture.PollAsync(webView, "window.__result");
        Assert.NotNull(result);
        // The page saw the error object: its code, message, and data.
        string inner = JsonSerializer.Deserialize<string>(result)!;
        Assert.Contains("\"code\":1001", inner);
        Assert.Contains("\"message\":\"Camera permission denied\"", inner);
        Assert.Contains("\"data\":{\"permission\":\"camera\"}", inner);
    }

    [Fact]
    public async Task AnUnregisteredMethodGetsMethodNotFound()
    {
        using var test = new TestBridge();
        await using TestWebView page = await _fixture.CreateWebViewAsync();
        CoreWebView2 webView = page.WebView;
        await test.Bridge.AttachAsync(webView);
        await _fixture.NavigateToTestPageAsync(webView);
        Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

        await CallAsync(webView, "device.nothing");
        Assert.Equal("\"-32601\"", await _fixture.PollAsync(webView, "window.__result"));
    }

    [Fact]
    public async Task AnUnregisteredMethodAfterUnregisterGetsMethodNotFoundAgain()
    {
        using var test = new TestBridge();
        test.Bridge.Register("device.getInfo", _ => Task.FromResult<object?>(null));
        Assert.True(test.Bridge.Unregister("device.getInfo"));
        await using TestWebView page = await _fixture.CreateWebViewAsync();
        CoreWebView2 webView = page.WebView;
        await test.Bridge.AttachAsync(webView);
        await _fixture.NavigateToTestPageAsync(webView);
        Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

        await CallAsync(webView, "device.getInfo");
        Assert.Equal("\"-32601\"", await _fixture.PollAsync(webView, "window.__result"));
    }

    [Fact]
    public async Task ANonStringMessageIsDroppedAndTheBridgeKeepsWorking()
    {
        using var test = new TestBridge();
        test.Bridge.Register("device.ping", _ => Task.FromResult<object?>(null));
        await using TestWebView page = await _fixture.CreateWebViewAsync();
        CoreWebView2 webView = page.WebView;
        await test.Bridge.AttachAsync(webView);
        await _fixture.NavigateToTestPageAsync(webView);
        Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

        // An object is not a string message: dropped as invalid, with no answer.
        await _fixture.EvaluateAsync(webView, "window.chrome.webview.postMessage({ not: 'a string' });");
        Assert.True(await WaitForDiagnosticAsync(test, DiagnosticKind.InvalidMessage));

        // The receiver keeps processing later messages (spec section 11).
        await CallAsync(webView, "device.ping");
        Assert.Equal("\"RESULT\"", await _fixture.PollAsync(webView, "window.__result"));
    }

    [Fact]
    public async Task AnOversizedMessageIsDroppedWithoutAnAnswer()
    {
        using var test = new TestBridge();
        test.Bridge.Register("device.ping", _ => Task.FromResult<object?>(null));
        await using TestWebView page = await _fixture.CreateWebViewAsync();
        CoreWebView2 webView = page.WebView;
        await test.Bridge.AttachAsync(webView);
        await _fixture.NavigateToTestPageAsync(webView);
        Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

        // Over the 1 MiB limit: dropped before parsing, with no answer
        // (spec section 10.2), reported to the diagnostics hook.
        await _fixture.EvaluateAsync(webView,
            "window.chrome.webview.postMessage('{\"id\":\"js-big\",\"method\":\"device.ping\",\"pad\":\"" +
            new string('x', Bridge.DefaultMaxMessageSize) + "\"}');");
        Assert.True(await WaitForDiagnosticAsync(test, DiagnosticKind.MessageTooLarge));

        await CallAsync(webView, "device.ping");
        Assert.Equal("\"RESULT\"", await _fixture.PollAsync(webView, "window.__result"));
    }

    [Fact]
    public async Task ADetachedBridgeStopsAnswering()
    {
        using var test = new TestBridge();
        test.Bridge.Register("device.ping", _ => Task.FromResult<object?>(null));
        await using TestWebView page = await _fixture.CreateWebViewAsync();
        CoreWebView2 webView = page.WebView;
        await test.Bridge.AttachAsync(webView);
        await _fixture.NavigateToTestPageAsync(webView);
        Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

        test.Bridge.Detach();

        // The page's next call gets no response: it ends in its own timeout.
        await _fixture.EvaluateAsync(webView,
            "window.__result = null; SlimBridge.bridge.call('device.ping', undefined, { timeout: 1000 })" +
            ".then(result => { window.__result = 'RESULT'; }, error => { window.__result = String(error.code); });");
        Assert.Equal("\"-32001\"", await _fixture.PollAsync(webView, "window.__result"));
    }

    [Fact]
    public void TheRuntimeIsSupportedAndTheVersionsAreOne()
    {
        Assert.True(Bridge.IsSupported, "The CI windows runner has the WebView2 Runtime");
        Assert.Equal(new[] { 1 }, Bridge.ProtocolVersions);
        Assert.Equal(1_048_576, Bridge.DefaultMaxMessageSize);
    }

    /// <summary>
    /// Calls <paramref name="method"/> from the page with the shim's bridge and
    /// records the outcome in <c>window.__result</c>: the JSON of the result,
    /// or <c>ERR {code}</c> for an error, or what <paramref name="errorScript"/>
    /// writes.
    /// </summary>
    private Task CallAsync(CoreWebView2 webView, string method, string? parameters = null, string? errorScript = null) =>
        // The call runs in the page; the script returns at once.
        _fixture.EvaluateAsync(webView,
            $"window.__result = null; SlimBridge.bridge.call('{method}'{(parameters is null ? "" : ", " + parameters)})" +
            ".then(result => { window.__result = JSON.stringify(result); }," +
            (errorScript ?? " error => { window.__result = 'ERR ' + error.code; });"));

    private static async Task<bool> WaitForDiagnosticAsync(TestBridge test, DiagnosticKind kind, int timeoutMs = 5_000)
    {
        DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
        while (DateTime.UtcNow < deadline)
        {
            if (test.Diagnostics.Any(diagnostic => diagnostic.Kind == kind)) return true;
            await Task.Delay(50);
        }
        return false;
    }
}