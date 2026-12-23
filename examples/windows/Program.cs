//
// The Windows example app (#47): a WinForms window with a WebView2 control,
// showing the SlimBridge.WebView2 adapter at work (examples/windows/README.md):
//
// - a page → app call: the page calls demo.add and demo.status
// - an app → page event: "Emit demo.tick" sends a demo.tick event
// - an app → page call: "Call page.getState" runs a method the page registered
// - the origin allowlist: the demo module allows the page's origin,
//   https://app.example, and nothing else
//
// Every bridge method runs on the thread that owns the web view: this app
// creates everything on the UI thread and calls the bridge from there.
//

using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Web.WebView2.Core;
using ProjectFlora.SlimBridge;
using ProjectFlora.SlimBridge.WebView2;
// The control's type is named like the adapter's namespace above, so it gets an alias.
using WinFormsWebView2 = Microsoft.Web.WebView2.WinForms.WebView2;

namespace ProjectFlora.SlimBridge.Example;

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        Application.Run(new ExampleForm());
    }
}

/// <summary>
/// The example window: the page on top, the app's side of the demo below —
/// two buttons and a log.
/// </summary>
internal sealed class ExampleForm : Form
{
    /// <summary>
    /// The origin the page is served at: the virtual host mapping below makes
    /// the bundled web/ folder answer at https://app.example, a real origin
    /// the demo module's allowlist can name. A file:// page has an opaque
    /// origin and matches no entry (examples/windows/README.md).
    /// </summary>
    private const string PageOrigin = "https://app.example";

    private readonly WinFormsWebView2 _webView = new() { Dock = DockStyle.Fill };
    private readonly Button _emitButton = new() { Text = "Emit demo.tick", Enabled = false };
    private readonly Button _callButton = new() { Text = "Call page.getState", Enabled = false };
    private readonly TextBox _log = new()
    {
        Dock = DockStyle.Fill,
        Multiline = true,
        ReadOnly = true,
        ScrollBars = ScrollBars.Vertical,
        Font = SystemFonts.MessageBoxFont,
    };

    private Bridge? _bridge;
    private bool _closing; // Set in OnFormClosing: stops the startup handler after its awaits.
    private int _tickCount;

    public ExampleForm()
    {
        Text = "SlimBridge example";
        Width = 1000;
        Height = 700;
        StartPosition = FormStartPosition.CenterScreen;

        TableLayoutPanel panel = new() { Dock = DockStyle.Bottom, Height = 220, Padding = new Padding(8) };
        panel.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 170));
        panel.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        panel.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        panel.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        panel.Controls.Add(_emitButton, 0, 0);
        panel.Controls.Add(_callButton, 1, 0);
        panel.Controls.Add(_log, 0, 1);
        panel.SetColumnSpan(_log, 2);

        Controls.Add(_webView);
        Controls.Add(panel);

        _emitButton.Click += OnEmitClick;
        _callButton.Click += OnCallClick;
        Load += OnLoadAsync;
        FormClosing += OnFormClosing;
    }

    /// <summary>
    /// Sets up the bridge and the web view, then loads the page: the same
    /// order as every SlimBridge app — create the bridge, register the
    /// handlers, set the allowlists, attach, and only then navigate.
    /// </summary>
    private async void OnLoadAsync(object? sender, EventArgs e)
    {
        try
        {
            // The installed Runtime supports the bridge's interfaces? The
            // Windows counterpart of Android's Bridge.isSupported(): check it
            // before creating the web view, and show a message instead of
            // crashing when it is missing (the bridge fails closed; see
            // windows/README.md, "WebView2 Runtime: feature check, fail closed").
            if (!Bridge.IsSupported)
            {
                Log("the WebView2 Runtime does not support the bridge");
                MessageBox.Show(this,
                    "The WebView2 Runtime is missing, or lacks the interfaces the bridge needs. Update the WebView2 Runtime.",
                    "SlimBridge example", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }

            // The WebView2 control creates its CoreWebView2 here. The window
            // must have a handler by then; Load runs after the first paint.
            await _webView.EnsureCoreWebView2Async();
            // The window may have closed while the control was initializing:
            // the bridge does not exist yet, so OnFormClosing had nothing to
            // detach, and this handler must stop before touching the control
            // again (see OnFormClosing).
            if (_closing)
                return;
            CoreWebView2 core = _webView.CoreWebView2;

            // Serve the bundled web/ folder at https://app.example, so the
            // page has a real origin the allowlist can name. The mapping is
            // on the web view, and its origin survives navigation.
            string webFolder = Path.Combine(AppContext.BaseDirectory, "web");
            core.SetVirtualHostNameToFolderMapping("app.example", webFolder, CoreWebView2HostResourceAccessKind.DenyCors);

            _bridge = new Bridge(new Bridge.Options
            {
                // Protocol problems go to the log; nothing there reaches the page.
                OnDiagnostic = diagnostic => Log($"diagnostic: {diagnostic}"),
            });

            // A page → app call: the page's demo.add and demo.status buttons.
            _bridge.Register("demo.add", parameters =>
            {
                // The page checks that a and b are integers within ±(2^53 - 1)
                // and checks the result with Number.isSafeInteger: read the
                // operands as long, so their sum cannot overflow either, and
                // answer with the sum as a plain number, like the Android and
                // Apple examples. A thrown BridgeException reaches the page as
                // its error object (code outside the protocol's reserved range).
                if (!TryGetInt64(parameters, "a", out long a) || !TryGetInt64(parameters, "b", out long b))
                    throw new BridgeException(1, "a and b must be integers");
                return Task.FromResult<object?>(a + b);
            });
            _bridge.Register("demo.status", _ => Task.FromResult<object?>(new
            {
                os = RuntimeInformation.OSDescription,
                runtime = CoreWebView2Environment.GetAvailableBrowserVersionString(),
                dotnet = Environment.Version.ToString(),
            }));

            // The origin allowlist: only the page's origin may call demo.*.
            // A module without an allowlist is not callable from any origin.
            _bridge.SetAllowedOrigins("demo", AllowedOrigins.Origins(PageOrigin));
            // The delivery allowlist: Emit and CallAsync reach the page only
            // while its origin is on it. Delivery is closed by default.
            _bridge.SetDeliveryAllowedOrigins(AllowedOrigins.Origins(PageOrigin));

            // Attach before loading: pages that start loading after this call
            // get the JS shim and run the handshake.
            await _bridge.AttachAsync(core);
            // The window may have closed while the shim was registering:
            // OnFormClosing detached the bridge, AttachAsync unwound the
            // registration and returned normally (Bridge.cs), so stop here —
            // navigating now would run on the closing or disposed control.
            if (_closing)
                return;
            core.Navigate($"{PageOrigin}/index.html");

            _emitButton.Enabled = true;
            _callButton.Enabled = true;
            Log("bridge attached; the page loads next");
        }
        catch (Exception) when (_closing)
        {
            // The window closed while startup was pending: the control is
            // being disposed, and the disposal can fault the await itself.
            // This handler is async void, so an escaped exception would
            // crash the app during shutdown. The window is going away, so
            // there is nothing to warn about and no UI left to log to:
            // stop quietly instead.
        }
        catch (WebView2RuntimeNotFoundException error)
        {
            // No Runtime is installed: the probe above (Bridge.IsSupported
            // calls GetAvailableBrowserVersionString) and the control's
            // initialization both surface this as the SDK's exception. This
            // handler is async void, so an escaped exception would crash the
            // app: show the same warning the check above shows.
            Log($"the WebView2 Runtime is missing: {error.Message}");
            MessageBox.Show(this,
                "The WebView2 Runtime is missing, or lacks the interfaces the bridge needs. Update the WebView2 Runtime.",
                "SlimBridge example", MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
        catch (WebView2NotSupportedException error)
        {
            // The installed Runtime lacks an interface the bridge needs: the
            // bridge fails closed, so show why instead of crashing.
            Log($"the bridge cannot attach: {error.Message}");
            MessageBox.Show(this, error.Message, "SlimBridge example", MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
    }

    /// <summary>An app → page event: the page's demo.tick listener shows each one.</summary>
    private void OnEmitClick(object? sender, EventArgs e)
    {
        _tickCount += 1;
        // JsonObject members keep their insertion order; JsonNumber is one of
        // the core's payload types (windows/README.md, "Native-to-JS delivery").
        JsonObject data = new();
        data.Set("count", JsonNumber.Of(_tickCount));
        Emit(data);
    }

    /// <summary>An app → page call: the page's page.getState handler answers.</summary>
    private async void OnCallClick(object? sender, EventArgs e)
    {
        try
        {
            // Messages made before the page's handshake completes wait in a
            // queue and go out right after it connects (spec section 13.6),
            // so the button works while the page is still loading.
            JsonValue state = await _bridge!.CallAsync("page.getState", timeout: TimeSpan.FromSeconds(5));
            Log($"page.getState answered: {state.ToJsonText()}");
        }
        catch (BridgeException error)
        {
            Log($"page.getState failed: {error.Code}: {error.Message}");
        }
    }

    private void Emit(JsonValue data)
    {
        try
        {
            _bridge!.Emit("demo.tick", data);
            Log($"demo.tick emitted (count {_tickCount})");
        }
        catch (BridgeException error)
        {
            Log($"demo.tick failed: {error.Code}: {error.Message}");
        }
    }

    /// <summary>
    /// Marks the form as closing, then detaches the bridge. The flag is set
    /// first so that the startup handler (OnLoadAsync), which may be parked
    /// at one of its awaits, sees the window going away and stops before it
    /// touches the control again. Detaching alone is not enough: when the
    /// bridge is still null (the window closed before the bridge was
    /// assigned) there is nothing to detach, and when AttachAsync is mid-
    /// registration a detach unwinds it but returns normally, letting the
    /// handler run on past the await.
    /// </summary>
    private void OnFormClosing(object? sender, FormClosingEventArgs e)
    {
        _closing = true;
        _bridge?.Detach();
    }

    private void Log(string message)
    {
        _log.AppendText($"{DateTime.Now:HH:mm:ss}  {message}{Environment.NewLine}");
    }

    /// <summary>Reads an integer parameter, rejecting anything that is not one.</summary>
    private static bool TryGetInt64(JsonElement parameters, string name, out long value)
    {
        value = 0;
        return parameters.TryGetProperty(name, out JsonElement element) && element.TryGetInt64(out value);
    }
}
