//
// The public API of the Windows adapter: connects BridgeCore to a
// CoreWebView2 (windows/README.md, "Hosts").
//

using System.Text.Json;
using System.Runtime.InteropServices;
using Microsoft.Web.WebView2.Core;
using ProjectFlora.SlimBridge;

namespace ProjectFlora.SlimBridge.WebView2;

/// <summary>
/// The native side of SlimBridge for a WebView2 <see cref="CoreWebView2"/>.
///
/// Register handlers and the origins that may use each module, then attach
/// the bridge to the web view's <see cref="CoreWebView2"/> once
/// <c>EnsureCoreWebView2Async</c> has completed, before loading the page:
///
/// ```csharp
/// var bridge = new Bridge();
/// bridge.Register("math.add", parameters =&gt; Task.FromResult&lt;object?&gt;(new
/// {
///     sum = parameters.GetProperty("a").GetInt32() + parameters.GetProperty("b").GetInt32(),
/// }));
/// bridge.SetAllowedOrigins("math", AllowedOrigins.Origins("https://app.example"));
/// await bridge.AttachAsync(webView.CoreWebView2);
/// webView.CoreWebView2.Navigate("https://app.example/");
/// ```
///
/// The page calls <c>SlimBridge.bridge.call("math.add", { a: 1, b: 2 })</c>
/// through the JS shim the bridge injects.
///
/// One bridge serves one web view, and is attached once. It injects the JS
/// shim (unless <see cref="Options.InjectsShim"/> is <c>false</c>), runs the
/// handshake in every page, and answers the page's requests over
/// <c>WebMessageReceived</c> and <c>PostWebMessageAsString</c>, the string
/// channel the JS transport uses.
///
/// Access is denied by default: a module is callable only from the origins
/// on its allowlist (<see cref="SetAllowedOrigins"/>), checked against the
/// document that sent each request. Requests from other origins get -32000
/// (Origin not allowed) and never reach a handler. Only the top-level
/// document can use the bridge: WebView2 delivers an iframe's messages to
/// <c>CoreWebView2Frame</c>, which the bridge does not listen to, so an
/// iframe never connects, whatever its origin.
///
/// Every method must be called on the thread that owns the web view (the UI
/// thread); handler results are answered there too, wherever the handler
/// completed.
/// </summary>
public sealed class Bridge : IDisposable
{
    /// <summary>Options for a <see cref="Bridge"/>.</summary>
    public sealed class Options
    {
        /// <summary>
        /// The size limit in UTF-8 bytes, at least 1 MiB (the default, spec
        /// section 10). Use the same limit on the page's bridge.
        /// </summary>
        public int MaxMessageSize { get; init; } = DefaultMaxMessageSize;

        /// <summary>
        /// <c>true</c> (the default) injects the JS shim into every page.
        /// Set it to <c>false</c> for pages that bundle the <c>slimbridge</c>
        /// npm package.
        /// </summary>
        public bool InjectsShim { get; init; } = true;

        /// <summary>
        /// Receives protocol problems, on the thread that owns the web view.
        /// Nothing reported there reaches the page. An exception it throws is
        /// ignored, so that message handling always continues.
        /// </summary>
        public Action<Diagnostic>? OnDiagnostic { get; init; }
    }

    private enum State
    {
        New,
        Attached,
        Detached,
    }

    private readonly bool _injectsShim;
    private readonly BridgeCore _core;
    private State _state = State.New;
    private CoreWebView2? _webView;
    private string? _shimScriptId;
    private SynchronizationContext? _syncContext;

    /// <summary>A bridge with the default options.</summary>
    public Bridge() : this(null) { }

    /// <summary>A bridge with <paramref name="options"/>, or the defaults when it is <c>null</c>.</summary>
    public Bridge(Options? options)
    {
        options ??= new Options();
        if (options.MaxMessageSize < ProtocolRules.MinimumMaxMessageSize)
            throw new ArgumentOutOfRangeException(nameof(options), options.MaxMessageSize,
                $"MaxMessageSize must be at least {ProtocolRules.MinimumMaxMessageSize} bytes (spec section 10)");
        _injectsShim = options.InjectsShim;
        _core = new BridgeCore(options.MaxMessageSize, options.OnDiagnostic, Post);
    }

    /// <summary>
    /// Registers the handler for a method name (<c>module.member</c>,
    /// lowerCamelCase segments, at most 128 characters). See
    /// <see cref="MethodHandler"/> for what the handler receives and returns.
    /// </summary>
    /// <exception cref="BridgeRegistrationException">For an invalid name, a name in the reserved
    /// <c>slimbridge</c> module, or a name that already has a handler.</exception>
    public void Register(string method, MethodHandler handler) => _core.Register(method, handler);

    /// <summary>
    /// Registers a handler that returns nothing: the page receives
    /// <c>"result": null</c> (spec section 5).
    /// </summary>
    public void Register(string method, Func<JsonElement, Task> handler) =>
        _core.Register(method, async parameters =>
        {
            await handler(parameters).ConfigureAwait(false);
            return null;
        });

    /// <summary>Removes the handler for <paramref name="method"/>. Later requests get -32601. Returns whether it had one.</summary>
    public bool Unregister(string method) => _core.Unregister(method);

    /// <summary>
    /// Sets the origins that may call the methods of
    /// <paramref name="module"/>, the first segment of their names
    /// (<c>math</c> for <c>math.add</c>). It replaces the module's previous
    /// allowlist and applies to the next request.
    ///
    /// A module without an allowlist is not callable from any origin. The
    /// origin is that of the top-level document that sent the request;
    /// documents with an opaque origin (<c>about:blank</c>, <c>data:</c>,
    /// <c>file:</c>, a page loaded with <c>NavigateToString</c>) are allowed
    /// only by <see cref="AllowedOrigins.Any"/>. The <c>slimbridge</c> module
    /// (the handshake) is not subject to allowlists.
    ///
    /// Known limitation: the origin is taken from the document's URL, the
    /// message <c>Source</c>, because WebView2 does not report the document's
    /// security origin. A top-level document sandboxed by a
    /// <c>Content-Security-Policy: sandbox</c> header is therefore treated as
    /// its URL's origin, not as opaque. Do not serve untrusted content as a
    /// sandboxed top-level document from an allowlisted origin (issue #196).
    /// </summary>
    /// <exception cref="BridgeRegistrationException">With
    /// <see cref="BridgeRegistrationException.Reason.InvalidModule"/> when
    /// <paramref name="module"/> is not one lowerCamelCase segment, with
    /// <see cref="BridgeRegistrationException.Reason.ReservedName"/> for
    /// <c>slimbridge</c>, or with
    /// <see cref="BridgeRegistrationException.Reason.InvalidOrigin"/> when an
    /// entry of <paramref name="allowed"/> is not an origin of the form
    /// <c>scheme://host</c> or <c>scheme://host:port</c>. The allowlist does
    /// not change then.</exception>
    public void SetAllowedOrigins(string module, AllowedOrigins allowed) => _core.SetAllowedOrigins(module, allowed);

    /// <summary>
    /// Removes the origin allowlist of <paramref name="module"/>: no origin
    /// may call it anymore. Returns whether the module had an allowlist.
    /// </summary>
    public bool RemoveAllowedOrigins(string module) => _core.RemoveAllowedOrigins(module);

    /// <summary>
    /// Attaches the bridge to <paramref name="webView"/>: adds the
    /// <c>WebMessageReceived</c> handler and, unless
    /// <see cref="Options.InjectsShim"/> is <c>false</c>, the JS shim as a
    /// document-start script.
    ///
    /// Pages that start loading after this call get the shim. A page that is
    /// already loaded does not: reload it, or attach before loading. A page
    /// that loads after attaching runs its own handshake; the bridge sends
    /// <c>slimbridge.ready</c> when each page has loaded, and once here when
    /// the page had already loaded before the attach.
    /// </summary>
    /// <exception cref="WebView2NotSupportedException">When the installed
    /// Runtime lacks an interface the bridge needs. Nothing is attached then.
    /// Check <see cref="IsSupported"/> first to choose a fallback.</exception>
    /// <exception cref="InvalidOperationException">When the bridge was already attached.</exception>
    public async Task AttachAsync(CoreWebView2 webView)
    {
        ArgumentNullException.ThrowIfNull(webView);
        if (_state != State.New)
            throw new InvalidOperationException("A bridge is attached once; create a new bridge for another attach");

        // The attachment is reserved before the first await: a second
        // AttachAsync is then refused, and a Detach during the shim
        // registration unwinds this attempt when it resumes.
        _state = State.Attached;
        _webView = webView;

        // Handler results and replies go out on the thread that owns the web
        // view, like every other bridge action.
        _syncContext = SynchronizationContext.Current;
        bool pageLoaded = !string.IsNullOrEmpty(webView.Source);
        try
        {
            if (_injectsShim)
            {
                // No ConfigureAwait(false): WebView2 completes its async calls
                // on a pool thread, and its members may only be touched on the
                // UI thread, so the continuation after this await must go back
                // through the synchronization context, like the WPF and
                // WinForms samples await it.
                _shimScriptId = await RegisterShim(webView, Shim.Load());
            }
            if (_state != State.Attached)
            {
                // Detached while the script registration was pending: it could
                // not remove the script, so this attempt unwinds it.
                RemoveShimScript(webView);
                return;
            }
            webView.WebMessageReceived += OnWebMessageReceived;
            webView.ContentLoading += OnContentLoading;
            webView.NavigationCompleted += OnNavigationCompleted;
        }
        catch (COMException error)
        {
            // Never half attached: unwind, and leave the bridge attachable
            // again, like a failed Android attach leaves it — unless a Detach
            // ran while the registration was pending: it already detached the
            // core for good, so the bridge stays detached, and a later attach
            // cannot report success while every message is dropped.
            RemoveShimScript(webView);
            RemoveWebHandlers(webView);
            _shimScriptId = null;
            _webView = null;
            if (_state != State.Detached) _state = State.New;
            throw new WebView2NotSupportedException(error);
        }
        if (pageLoaded && _state == State.Attached) _core.SendReady(Send);
    }

    /// <summary>
    /// Detaches the bridge: removes its message handler and its shim script
    /// from the web view. Pages that are already loaded keep their shim, but
    /// their messages no longer reach the native side. A request whose handler
    /// is still running gets no reply.
    ///
    /// A detached bridge cannot be attached again. Calling it twice, or before
    /// <see cref="AttachAsync"/>, is a no-op.
    /// </summary>
    public void Detach()
    {
        if (_state == State.Detached) return;
        CoreWebView2? webView = _webView;
        if (webView != null)
        {
            RemoveWebHandlers(webView);
            RemoveShimScript(webView);
        }
        _shimScriptId = null;
        _webView = null;
        _state = State.Detached;
        _core.Detach();
    }

    /// <summary>Detaches the bridge.</summary>
    public void Dispose() => Detach();

    private void RemoveWebHandlers(CoreWebView2 webView)
    {
        webView.WebMessageReceived -= OnWebMessageReceived;
        webView.ContentLoading -= OnContentLoading;
        webView.NavigationCompleted -= OnNavigationCompleted;
    }

    /// <summary>
    /// Test seam: the shim registration the attach performs, replaced by a
    /// test to make the pending registration fail. Null in normal use, which
    /// is the real <c>AddScriptToExecuteOnDocumentCreatedAsync</c>. Not part
    /// of the public API.
    /// </summary>
    internal Func<CoreWebView2, string, Task<string>>? RegisterShimForTests { get; set; }

    private Task<string> RegisterShim(CoreWebView2 webView, string shim) =>
        RegisterShimForTests?.Invoke(webView, shim) ?? webView.AddScriptToExecuteOnDocumentCreatedAsync(shim);

    /// <summary>Removes the shim script this bridge added, if it has one.</summary>
    private void RemoveShimScript(CoreWebView2 webView)
    {
        if (_shimScriptId == null) return;
        try
        {
            webView.RemoveScriptToExecuteOnDocumentCreated(_shimScriptId);
        }
        catch (COMException)
        {
            // The web view may be gone by now; there is nothing left to remove then.
        }
        _shimScriptId = null;
    }

    /// <summary>Posts a message to the page over the string channel.</summary>
    private void Send(string text) => _webView?.PostWebMessageAsString(text);

    /// <summary>
    /// Runs <paramref name="action"/> on the thread that owns the web view:
    /// through its synchronization context when there is one (the UI thread of
    /// a WPF or WinForms app), and directly otherwise.
    /// </summary>
    private void Post(Action action)
    {
        SynchronizationContext? context = _syncContext;
        if (context != null)
        {
            context.Post(_ => action(), null);
        }
        else
        {
            action();
        }
    }

    private void OnWebMessageReceived(object? sender, CoreWebView2WebMessageReceivedEventArgs e)
    {
        // Only string messages are protocol messages: the JS transport sends
        // text (js/src/transports.ts). Any other payload, such as the object
        // of a PostWebMessageAsJson, throws here and is dropped as invalid.
        string? text;
        try
        {
            text = e.TryGetWebMessageAsString();
        }
        catch (ArgumentException)
        {
            text = null;
        }
        // The origin of the sending document decides which modules it may
        // call (#44). WebMessageReceived is raised only for the top-level
        // document: an iframe's postMessage goes to
        // CoreWebView2Frame.WebMessageReceived, which the bridge does not
        // subscribe to, so subframes never reach the core.
        string? source;
        try
        {
            source = e.Source;
        }
        catch (COMException)
        {
            // No source, no origin: treated as opaque, so it fails closed.
            source = null;
        }
        _core.Receive(text, source, Send);
    }

    private void OnContentLoading(object? sender, CoreWebView2ContentLoadingEventArgs e)
    {
        // A new main-frame document begins: a new JavaScript context, and a
        // new handshake (spec section 13.4). ContentLoading is raised before
        // any content loads, including the document-start shim scripts, so the
        // new page's hello meets the fresh state, and it is not raised for a
        // same-page navigation (a hash or the history API) or for a page
        // restored from the back/forward cache, which keep their context and
        // their handshake.
        _core.PageStarted();
    }

    private void OnNavigationCompleted(object? sender, CoreWebView2NavigationCompletedEventArgs e)
    {
        if (!e.IsSuccess) return;
        // The page has loaded and can receive messages: the ready signal
        // (spec section 13.4). A page that answered its hello first is already
        // connected and ignores it; a page whose first hello was lost sends a
        // new one because of it.
        _core.SendReady(Send);
    }

    /// <summary>The size limit every implementation accepts, and the default: 1 MiB (spec section 10).</summary>
    public static int DefaultMaxMessageSize => ProtocolRules.MinimumMaxMessageSize;

    /// <summary>The protocol versions this package supports (spec section 13.2).</summary>
    public static IReadOnlyList<int> ProtocolVersions { get; } = ProtocolRules.SupportedVersions;

    /// <summary>
    /// Whether a WebView2 Runtime is installed and the SDK can create an
    /// environment with it, like <c>Bridge.isSupported()</c> on Android. When
    /// it is <c>false</c>, <see cref="AttachAsync"/> throws
    /// <see cref="WebView2NotSupportedException"/>; choose a fallback, such as
    /// a page without native features or a prompt to update the WebView2
    /// Runtime.
    ///
    /// The Runtime is Evergreen and updates on its own, so there is no minimum
    /// Runtime version to compare (windows/README.md, "Minimums"); an
    /// interface the installed Runtime lacks surfaces as
    /// <see cref="WebView2NotSupportedException"/> from
    /// <see cref="AttachAsync"/> instead.
    /// </summary>
    public static bool IsSupported => CoreWebView2Environment.GetAvailableBrowserVersionString() != null;
}

/// <summary>
/// The installed WebView2 Runtime does not support an interface the bridge
/// needs, so <see cref="Bridge.AttachAsync"/> attached nothing. Check
/// <see cref="Bridge.IsSupported"/> first to choose a fallback.
///
/// The bridge never falls back to a channel that does not report the sender's
/// origin (such as host objects), so the origin allowlist is always enforced
/// on this transport.
/// </summary>
public sealed class WebView2NotSupportedException : NotSupportedException
{
    /// <summary>
    /// The Runtime lacks one of the <c>ICoreWebView2</c> interfaces the bridge
    /// needs: <c>AddScriptToExecuteOnDocumentCreatedAsync</c>,
    /// <c>WebMessageReceived</c>, <c>PostWebMessageAsString</c>, and
    /// <c>NavigationCompleted</c>.
    /// </summary>
    public WebView2NotSupportedException(Exception cause)
        : base(
            "The installed WebView2 Runtime does not support the interfaces the bridge needs; update the WebView2 Runtime",
            cause) { }
}