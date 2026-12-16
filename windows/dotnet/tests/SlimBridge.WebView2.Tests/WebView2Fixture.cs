using Microsoft.Web.WebView2.Core;
using Xunit;

namespace SlimBridge.WebView2.Tests;

/// <summary>
/// A hidden WebView2 host for the integration tests: a dedicated STA thread
/// with a message pump (the thread WebView2 events fire on and the thread the
/// adapter answers from), one environment for the whole run, and a fresh web
/// view per test. It runs on Windows with the WebView2 Runtime installed; the
/// CI windows job provides both.
/// </summary>
public sealed class WebView2Fixture : IAsyncLifetime
{
    private const string Page = "<!doctype html><html><head><title>SlimBridge test</title></head><body><h1>SlimBridge</h1></body></html>";

    private Thread _uiThread = null!;
    private Form _form = null!;
    private readonly TaskCompletionSource<bool> _loopRunning = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private string _userDataFolder = null!;

    /// <summary>The environment every web view of the run is created in.</summary>
    public CoreWebView2Environment Environment { get; private set; } = null!;

    public async Task InitializeAsync()
    {
        _userDataFolder = Path.Combine(Path.GetTempPath(), "slimbridge-webview2-tests-" + Guid.NewGuid().ToString("N"));
        _uiThread = new Thread(ThreadBody) { IsBackground = true, Name = "webview2-test-ui" };
        _uiThread.SetApartmentState(ApartmentState.STA);
        _uiThread.Start();
        await _loopRunning.Task.WaitAsync(TimeSpan.FromSeconds(30));
        // The environment is created on the STA thread: CreateAsync fails with
        // RPC_E_CHANGED_MODE on a thread whose COM apartment is already MTA,
        // like the xunit test thread.
        Environment = await RunOnUiAsync(() => CoreWebView2Environment.CreateAsync(null, _userDataFolder));
    }

    private void ThreadBody()
    {
        // A hidden window: the controller needs a parent, and the tests never
        // show it. Creating the handle also installs the WinForms
        // synchronization context the adapter posts handler results through.
        _form = new Form
        {
            ShowInTaskbar = false,
            FormBorderStyle = FormBorderStyle.None,
            Width = 1280,
            Height = 720,
        };
        _ = _form.Handle;
        _loopRunning.TrySetResult(true);
        Application.Run();
    }

    /// <summary>A fresh, initialized web view in the hidden window, closed when disposed.</summary>
    public async Task<TestWebView> CreateWebViewAsync()
    {
        CoreWebView2Controller controller = await RunOnUiAsync(() => Environment.CreateCoreWebView2ControllerAsync(_form.Handle));
        return new TestWebView(controller);
    }

    /// <summary>Navigates the web view to the test page and waits for it to load.</summary>
    public async Task NavigateToTestPageAsync(CoreWebView2 webView)
    {
        Task<bool> loaded = WaitForLoadAsync(webView);
        await RunOnUiAsync(() =>
        {
            webView.NavigateToString(Page);
            return Task.FromResult(true);
        });
        if (!await loaded.WaitAsync(TimeSpan.FromSeconds(60)))
            throw new TimeoutException("The test page did not load in time");
    }

    private static Task<bool> WaitForLoadAsync(CoreWebView2 webView)
    {
        var loaded = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        void Handler(object? sender, CoreWebView2NavigationCompletedEventArgs e)
        {
            webView.NavigationCompleted -= Handler;
            loaded.TrySetResult(e.IsSuccess);
        }
        webView.NavigationCompleted += Handler;
        return loaded.Task;
    }

    /// <summary>Runs a script in the page and returns its result as JSON text (or <c>"null"</c>).</summary>
    public Task<string?> EvaluateAsync(CoreWebView2 webView, string script) =>
        RunOnUiAsync(() => webView.ExecuteScriptAsync(script));

    /// <summary>
    /// Evaluates <paramref name="script"/> until it returns something other
    /// than <c>null</c>, and returns that JSON text, or <c>null</c> when the
    /// deadline passes.
    /// </summary>
    public async Task<string?> PollAsync(CoreWebView2 webView, string script, int timeoutMs = 15_000)
    {
        DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
        while (DateTime.UtcNow < deadline)
        {
            string? result = await EvaluateAsync(webView, script);
            if (result is not (null or "null")) return result;
            await Task.Delay(100);
        }
        return null;
    }

    /// <summary>Shuts the host down.</summary>
    public async Task DisposeAsync()
    {
        if (_uiThread.IsAlive)
        {
            _form.BeginInvoke(Application.Exit);
            _uiThread.Join(TimeSpan.FromSeconds(10));
        }
        try
        {
            Directory.Delete(_userDataFolder, recursive: true);
        }
        catch (IOException)
        {
            // The Runtime may still hold a file; the temp directory cleans it up.
        }
    }

    /// <summary>Runs <paramref name="action"/> on the UI thread and awaits its result.</summary>
    private Task<T> RunOnUiAsync<T>(Func<Task<T>> action)
    {
        var result = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        _form.BeginInvoke(async () =>
        {
            try
            {
                result.TrySetResult(await action());
            }
            catch (Exception error)
            {
                result.TrySetException(error);
            }
        });
        return result.Task;
    }
}

/// <summary>A web view of one test: its controller, closed when the test ends.</summary>
public sealed class TestWebView : IAsyncDisposable
{
    internal TestWebView(CoreWebView2Controller controller) => Controller = controller;

    /// <summary>The controller; it owns the web view.</summary>
    public CoreWebView2Controller Controller { get; }

    /// <summary>The web view under test.</summary>
    public CoreWebView2 WebView => Controller.CoreWebView2;

    public ValueTask DisposeAsync()
    {
        try
        {
            Controller.Close();
        }
        catch (Exception)
        {
            // Best effort: the test is ending anyway.
        }
        return ValueTask.CompletedTask;
    }
}