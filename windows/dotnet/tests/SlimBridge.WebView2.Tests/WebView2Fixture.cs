using Microsoft.Web.WebView2.Core;
using Xunit;

namespace SlimBridge.WebView2.Tests;

/// <summary>
/// A hidden WebView2 host for the integration tests: a dedicated STA thread
/// with a message pump, one environment for the whole run, and a fresh web
/// view per test. Every WebView2 call runs on that thread, including the test
/// bodies: <see cref="RunAsync"/> creates the web view, attaches the bridge,
/// loads the test page, runs the body, and cleans up, all there. It runs on
/// Windows with the WebView2 Runtime installed; the CI windows job provides
/// both.
/// </summary>
public sealed class WebView2Fixture : IAsyncLifetime
{
    private const string Page = "<!doctype html><html><head><title>SlimBridge test</title></head><body><h1>SlimBridge</h1></body></html>";

    /// <summary>A second, distinct document: navigating to it starts a new page.</summary>
    internal const string SecondPage = "<!doctype html><html><head><title>SlimBridge test 2</title></head><body><h1>SlimBridge 2</h1></body></html>";

    private Thread _uiThread = null!;
    private Form _form = null!;
    private readonly TaskCompletionSource<bool> _loopRunning = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private string _userDataFolder = null!;
    private string _contentFolder = null!;

    /// <summary>
    /// The virtual hosts every web view serves <see cref="WriteContent"/>
    /// files from, as two distinct origins: <c>https://app.example</c> and
    /// <c>https://other.example</c>.
    /// </summary>
    internal static readonly string[] VirtualHosts = { "app.example", "other.example" };

    /// <summary>The environment every web view of the run is created in.</summary>
    public CoreWebView2Environment Environment { get; private set; } = null!;

    public async Task InitializeAsync()
    {
        _userDataFolder = Path.Combine(Path.GetTempPath(), "slimbridge-webview2-tests-" + Guid.NewGuid().ToString("N"));
        _contentFolder = Path.Combine(Path.GetTempPath(), "slimbridge-webview2-content-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_contentFolder);
        _uiThread = new Thread(ThreadBody) { IsBackground = true, Name = "webview2-test-ui" };
        _uiThread.SetApartmentState(ApartmentState.STA);
        _uiThread.Start();
        await _loopRunning.Task.WaitAsync(TimeSpan.FromSeconds(30));
        // The environment is created on the STA thread: CreateAsync fails with
        // RPC_E_CHANGED_MODE on a thread whose COM apartment is already MTA,
        // like the xunit test thread.
#if SLIMBRIDGE_WINUI
        Environment = await RunOnUiAsync(async () =>
            await CoreWebView2Environment.CreateWithOptionsAsync(null, _userDataFolder, new CoreWebView2EnvironmentOptions()));
#else
        Environment = await RunOnUiAsync(() => CoreWebView2Environment.CreateAsync(null, _userDataFolder));
#endif
    }

    private void ThreadBody()
    {
        // A hidden window: the controller needs a parent, and the tests never
        // show it. Creating the handle also gives the thread a message queue.
        _form = new Form
        {
            ShowInTaskbar = false,
            FormBorderStyle = FormBorderStyle.None,
            Width = 1280,
            Height = 720,
        };
        _ = _form.Handle;
        // Every await on this thread resumes here, through the form's queue,
        // whatever the thread's default synchronization context is: the WebView2
        // objects may only be touched on the thread that created them.
        SynchronizationContext.SetSynchronizationContext(new UiSynchronizationContext(_form));
        _loopRunning.TrySetResult(true);
        Application.Run();
    }

    /// <summary>
    /// Runs one test against a fresh web view: creates it in the hidden window,
    /// attaches <paramref name="bridge"/> (unless <paramref name="attach"/> is
    /// <c>false</c>), loads the test page, runs <paramref name="body"/>, and
    /// detaches and closes the web view afterwards. The whole run happens on
    /// the UI thread.
    /// </summary>
    public Task RunAsync(Bridge bridge, Func<CoreWebView2, Task> body, bool attach = true) => RunOnUiAsync(async () =>
    {
#if SLIMBRIDGE_WINUI
        var parent = CoreWebView2ControllerWindowReference.CreateFromWindowHandle((ulong)_form.Handle);
#else
        IntPtr parent = _form.Handle;
#endif
        CoreWebView2Controller controller = await Environment.CreateCoreWebView2ControllerAsync(parent);
        CoreWebView2 webView = controller.CoreWebView2;
        try
        {
            foreach (string host in VirtualHosts)
                webView.SetVirtualHostNameToFolderMapping(host, _contentFolder, CoreWebView2HostResourceAccessKind.Allow);
            if (attach) await bridge.AttachAsync(webView);
            await NavigateAsync(webView, Page);
            await body(webView);
        }
        finally
        {
            bridge.Detach();
            try
            {
                controller.Close();
            }
            catch (Exception)
            {
                // Best effort: the test is ending anyway.
            }
        }
        return true;
    });

    /// <summary>Navigates the web view to <paramref name="html"/> and waits for it to load.</summary>
    public async Task NavigateAsync(CoreWebView2 webView, string html)
    {
        Task<bool> loaded = WaitForLoadAsync(webView);
        await RunOnUiAsync(() =>
        {
            webView.NavigateToString(html);
            return Task.FromResult(true);
        });
        if (!await loaded.WaitAsync(TimeSpan.FromSeconds(60)))
            throw new TimeoutException("The page did not load in time");
    }

    /// <summary>
    /// Writes <paramref name="html"/> to the file <paramref name="name"/>,
    /// served at <c>https://{host}/{name}</c> on every
    /// <see cref="VirtualHosts"/> host.
    /// </summary>
    public void WriteContent(string name, string html) => File.WriteAllText(Path.Combine(_contentFolder, name), html);

    /// <summary>Navigates the web view to <paramref name="url"/> and waits for
    /// it to load. With <paramref name="ignoreAborted"/>, an earlier navigation
    /// that this one aborts does not end the wait.</summary>
    public async Task NavigateToUrlAsync(CoreWebView2 webView, string url, bool ignoreAborted = false)
    {
        Task<bool> loaded = WaitForLoadAsync(webView, ignoreAborted);
        await RunOnUiAsync(() =>
        {
            webView.Navigate(url);
            return Task.FromResult(true);
        });
        if (!await loaded.WaitAsync(TimeSpan.FromSeconds(60)))
            throw new TimeoutException($"{url} did not load in time");
    }

    private static Task<bool> WaitForLoadAsync(CoreWebView2 webView, bool ignoreAborted = false)
    {
        var loaded = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        void Handler(object? sender, CoreWebView2NavigationCompletedEventArgs e)
        {
            if (ignoreAborted && !e.IsSuccess) return;
            webView.NavigationCompleted -= Handler;
            loaded.TrySetResult(e.IsSuccess);
        }
        webView.NavigationCompleted += Handler;
        return loaded.Task;
    }

    /// <summary>Runs a script in the page and returns its result as JSON text (or <c>"null"</c>).</summary>
    public Task<string?> EvaluateAsync(CoreWebView2 webView, string script) =>
        RunOnUiAsync<string?>(async () => await webView.ExecuteScriptAsync(script));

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
        foreach (string folder in new[] { _userDataFolder, _contentFolder })
        {
            try
            {
                Directory.Delete(folder, recursive: true);
            }
            catch (IOException)
            {
                // The Runtime may still hold a file; the temp directory cleans it up.
            }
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

    /// <summary>
    /// Queues every post on the UI thread's message queue, so that an await
    /// started there resumes there: the WebView2 objects may only be touched
    /// on the thread that created them.
    /// </summary>
    private sealed class UiSynchronizationContext : SynchronizationContext
    {
        private readonly Control _control;

        public UiSynchronizationContext(Control control) => _control = control;

        public override void Post(SendOrPostCallback d, object? state) => _control.BeginInvoke(() => d(state));

        public override void Send(SendOrPostCallback d, object? state)
        {
            if (_control.InvokeRequired)
            {
                _control.Invoke(d, state);
            }
            else
            {
                // Never block on the thread that would have to run it.
                d(state);
            }
        }
    }
}
