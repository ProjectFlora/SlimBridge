//
// The public API of the Windows adapter: connects BridgeCore to a
// CoreWebView2 (windows/README.md, "Hosts").
//
// The sources of this directory are compiled twice: here, for the
// CoreWebView2 of the .NET SDK (WPF and WinForms), and in SlimBridge.WinUI,
// with SLIMBRIDGE_WINUI defined, for the one of the WinRT projection
// (WinUI 3). The two types have the same members.
//

using System.ComponentModel;
using System.Text.Json;
using System.Runtime.InteropServices;
using Microsoft.Web.WebView2.Core;
using ProjectFlora.SlimBridge;

#if SLIMBRIDGE_WINUI
namespace ProjectFlora.SlimBridge.WinUI;
#else
namespace ProjectFlora.SlimBridge.WebView2;
#endif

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
/// bridge.SetDeliveryAllowedOrigins(AllowedOrigins.Origins("https://app.example"));
/// await bridge.AttachAsync(webView.CoreWebView2);
/// webView.CoreWebView2.Navigate("https://app.example/");
/// ```
///
/// The page calls <c>SlimBridge.bridge.call("math.add", { a: 1, b: 2 })</c>
/// through the JS shim the bridge injects. The other direction is here too:
/// <see cref="CallAsync"/> runs a method the page registered, and
/// <see cref="Emit"/> pushes an event into the page.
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
/// iframe never connects, whatever its origin. Delivery is closed by default
/// too: <see cref="Emit"/> and <see cref="CallAsync"/> reach the page only
/// while its origin is on the delivery allowlist
/// (<see cref="SetDeliveryAllowedOrigins"/>, spec section 12.1).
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
    private readonly SerialWorker _parseWorker = new();
    private State _state = State.New;
    private CoreWebView2? _webView;
    private string? _shimScriptId;
    private SynchronizationContext? _syncContext;

    /// <summary>
    /// The DevTools Protocol event that reports each committed document's
    /// origin (issue #290), or <c>null</c> when it is not subscribed.
    /// </summary>
    private CoreWebView2DevToolsProtocolEventReceiver? _frameNavigated;

    /// <summary>
    /// The CSP sandbox state of the top-level document (issue #196): the
    /// navigation in progress, the classification of its response, and the
    /// state of the committed document that messages are judged by. See the
    /// class for the event ordering it handles.
    /// </summary>
    private readonly SandboxTracker _sandbox = new();

    /// <summary>
    /// Whether the ready signal is held back (conformance testing only, see
    /// <see cref="AttachForConformanceAsync"/>): while it is held, neither the
    /// attach of a loaded page nor a completed navigation sends
    /// <c>slimbridge.ready</c>.
    /// </summary>
    private bool _readyHeld;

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
        _core = new BridgeCore(options.MaxMessageSize, options.OnDiagnostic, Post, RunParse);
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
    /// only by <see cref="AllowedOrigins.AnyOrigin"/>. The <c>slimbridge</c> module
    /// (the handshake) is not subject to allowlists.
    ///
    /// A top-level document that its server sandboxes with a
    /// <c>Content-Security-Policy: sandbox</c> header (without
    /// <c>allow-same-origin</c>) is treated as opaque, as the Apple and
    /// Android adapters treat it: the adapter reads the document's response
    /// headers and reports its messages without an origin (issue #196). The
    /// origin is otherwise taken from the document's URL, the message
    /// <c>Source</c>, because WebView2 does not report the document's
    /// security origin. A document the adapter cannot classify — one whose
    /// response it is not told about, synthesized by a service worker or
    /// served from a cache without a response event, or one that committed
    /// before its response was seen — is reported without an origin for its
    /// whole life: a response dispatched after the commit is ignored, because
    /// the event has no ordering guarantee and the API offers no evidence
    /// that the response belongs to the top-level navigation, and the previous
    /// document's origin never authorizes it. A document that committed before
    /// the bridge attached is unknown too — its response arrived before the
    /// bridge subscribed, and WebView2 offers no API to classify it after the
    /// fact — until the next observed navigation classifies its own document
    /// (windows/README.md, "Origins and frames").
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
    /// Sets the origins of the pages that <see cref="Emit"/> and
    /// <see cref="CallAsync"/> may deliver to (spec section 12.1). It replaces
    /// the previous delivery allowlist and applies to the next message sent,
    /// including messages already waiting for the handshake. Switching to a
    /// rule that decides delivery without the document's withheld CSP
    /// classification also releases a connected document whose classification
    /// is unknown from the hold: the messages held for it are flushed here, in
    /// order, like the classification's own flush (issue #196). A rule that
    /// allows an opaque origin (<see cref="AllowedOrigins.AnyOrigin"/>) delivers the
    /// held messages to the document as an opaque origin's; an explicitly
    /// empty list — which allows no origin, so no classification could make
    /// delivery eligible under it — refuses them, like a closed delivery's.
    ///
    /// Delivery is closed by default: without a delivery allowlist, no event
    /// is delivered and every call fails with -32004 (Not connected). The
    /// origin is that of the top-level document that completed the page's
    /// handshake; documents with an opaque origin are allowed only by
    /// <see cref="AllowedOrigins.AnyOrigin"/>. The handshake itself, and the
    /// responses to the page's requests, are not subject to it.
    /// </summary>
    /// <exception cref="BridgeRegistrationException">With
    /// <see cref="BridgeRegistrationException.Reason.InvalidOrigin"/> when an
    /// entry of <paramref name="allowed"/> is not an origin of the form
    /// <c>scheme://host</c> or <c>scheme://host:port</c>. The allowlist does
    /// not change then.</exception>
    public void SetDeliveryAllowedOrigins(AllowedOrigins allowed) => _core.SetDeliveryAllowedOrigins(allowed, Send);

    /// <summary>
    /// Removes the delivery allowlist: no event or call is delivered to the
    /// page anymore, until <see cref="SetDeliveryAllowedOrigins"/> sets one
    /// again. The messages held for the page's unknown CSP classification are
    /// settled or dropped here, like the gate refuses them, instead of
    /// waiting for a classification that can no longer make delivery
    /// eligible. Returns whether the bridge had a delivery allowlist.
    /// </summary>
    public bool RemoveDeliveryAllowedOrigins() => _core.RemoveDeliveryAllowedOrigins(Send);

    /// <summary>
    /// Sends an event to the page (spec section 6): the page's bridge dispatches
    /// it to its listeners, as <c>SlimBridge.bridge.on(name, listener)</c>
    /// registers them.
    ///
    /// The event is fire and forget: it is never answered, so this returns when
    /// the event is queued or handed to the transport, not when the page
    /// received it. Events made before the page is known to be connected
    /// wait in the queue and are sent, in order, once it is (spec sections 13.4
    /// and 13.6). Events made after <see cref="Detach"/> are dropped
    /// silently. An event to a page whose origin is not on the delivery
    /// allowlist (<see cref="SetDeliveryAllowedOrigins"/>, spec section 12.1)
    /// is dropped and reported to <see cref="Options.OnDiagnostic"/> as
    /// <see cref="DiagnosticKind.DeliveryOriginNotAllowed"/>.
    ///
    /// Call it on the thread that owns the web view, like every bridge method.
    /// The event goes to the main frame, the only frame the bridge serves (an
    /// iframe never connects: its messages reach
    /// <c>CoreWebView2Frame.WebMessageReceived</c>, which the bridge does not
    /// subscribe to).
    /// </summary>
    /// <param name="eventName">A valid, non-reserved event name (spec section
    /// 8), such as <c>network.statusChanged</c>.</param>
    /// <param name="data">The payload. <c>null</c> omits the <c>data</c> member;
    /// <see cref="JsonNull.Instance"/> sends an explicit <c>null</c> (spec
    /// section 6).</param>
    /// <exception cref="ArgumentException">When <paramref name="eventName"/> is
    /// not a valid name, or is in the reserved <c>slimbridge</c> module.</exception>
    /// <exception cref="BridgeException">With -32003 (Message too large) when
    /// the event is over the size limit or nests deeper than the depth limit
    /// (spec section 10.1); the event is not sent, and the problem is reported
    /// to <see cref="Options.OnDiagnostic"/> as
    /// <see cref="DiagnosticKind.EventTooLarge"/>.</exception>
    public void Emit(string eventName, JsonValue? data = null) => _core.Emit(eventName, data, Send);

    /// <summary>
    /// Runs a method the page registered (with <c>SlimBridge.bridge.handle</c>),
    /// and returns its result (spec sections 4, 9.3, 12).
    ///
    /// The request is sent when the page is known to be connected; calls made
    /// before that wait in the queue and are sent, in order, once it is (spec
    /// sections 13.4 and 13.6). Its timeout runs from when the call
    /// was made, even while the request is still queued (spec section 9.3).
    ///
    /// Call it on the thread that owns the web view, like every bridge method.
    /// The request goes to the main frame, the only frame the bridge serves.
    /// </summary>
    /// <param name="method">A valid, non-reserved method name (spec section
    /// 8), such as <c>page.getScrollPosition</c>.</param>
    /// <param name="parameters">The <c>params</c> object, or <c>null</c> for
    /// none (spec section 4).</param>
    /// <param name="timeout">How long to wait for the response. <c>null</c> uses
    /// the 30 second default (spec section 9.3); <see cref="TimeSpan.Zero"/>
    /// disables the timeout. The maximum is 4,294,967,294 milliseconds (about
    /// 49.7 days, the limit of the timer the timeout runs on); a longer timeout
    /// is rejected.</param>
    /// <param name="cancellationToken">Cancels the call before its response
    /// arrives: the call fails with -32002 and, while it is still queued, is
    /// never sent (spec section 9.3).</param>
    /// <returns>The task completes with the page's <c>result</c>, which is
    /// <see cref="JsonNull.Instance"/> for <c>"result": null</c>, and faults
    /// with the errors the remarks list.</returns>
    /// <exception cref="ArgumentException">For an invalid or reserved name,
    /// a negative <paramref name="timeout"/>, or a <paramref name="timeout"/>
    /// over the maximum of 4,294,967,294 milliseconds (about 49.7 days).</exception>
    /// <remarks>The task faults with a <see cref="BridgeException"/>: the page's
    /// error object when it answers with one (its <c>data</c> arrives as
    /// <see cref="BridgeException.ErrorData"/>), or -32003 (Message too large,
    /// spec section 10.1), -32001 (Timeout), -32002 (Cancelled), and -32004
    /// (Not connected: the page went away or did not turn out to be connected,
    /// the request was not delivered, the page's origin is not on the delivery
    /// allowlist, or the bridge was detached; spec sections 9.3, 12.1, 13.4,
    /// 13.6). A call refused by the delivery allowlist is never sent, and is
    /// reported to
    /// <see cref="Options.OnDiagnostic"/> as
    /// <see cref="DiagnosticKind.DeliveryOriginNotAllowed"/>.</remarks>
    public Task<JsonValue> CallAsync(string method, JsonObject? parameters = null, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
        _core.CallAsync(method, parameters, timeout, cancellationToken, Send);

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
    ///
    /// It also enables the <c>Page</c> domain of the DevTools Protocol, to
    /// read the origin of each document (windows/README.md, "Origins and
    /// frames").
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
            webView.NavigationStarting += OnNavigationStarting;
            webView.FrameNavigationStarting += OnFrameNavigationStarting;
            webView.WebResourceResponseReceived += OnWebResourceResponseReceived;
        }
        catch (Exception error)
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
            if (IsSdkFailure(error)) throw new WebView2NotSupportedException(error);
            throw;
        }
        if (pageLoaded && _state == State.Attached)
        {
            // The page was loaded before the attach: its navigation and
            // response happened before the subscriptions, and WebView2 offers
            // no API to classify a document after the fact, so its
            // classification is unknown until the next observed navigation
            // classifies its own document (issue #196). The core is told so:
            // the document's messages are reported without an origin, and
            // delivery waits for the classification under an exact-origin
            // allowlist. The tracker is fresh at every attach, so this reports
            // the unknown state; a document observed from its start is
            // classified at its ContentLoading instead.
            _core.DocumentClassification(_sandbox.DocumentSandboxed, null, Send);
            if (!_readyHeld) _core.SendReady(Send);
        }
        if (_state == State.Attached) await ReportFrameOrigins(webView);
    }

    /// <summary>
    /// Asks the DevTools Protocol to report the origin of each document that
    /// commits (issue #290). It is an extra check that can only make a
    /// document opaque, so any failure is ignored: the classification by
    /// response headers works without it, and an attached bridge must not
    /// fail because of it.
    /// </summary>
    private async Task ReportFrameOrigins(CoreWebView2 webView)
    {
        try
        {
            _frameNavigated = webView.GetDevToolsProtocolEventReceiver("Page.frameNavigated");
            _frameNavigated.DevToolsProtocolEventReceived += OnFrameNavigated;
            await webView.CallDevToolsProtocolMethodAsync("Page.enable", "{}");
        }
        catch (Exception)
        {
            // Not available, or the web view is gone by now.
        }
    }

    /// <summary>
    /// Conformance testing only (conformance/README.md, "Late attachment"):
    /// attaches like <see cref="AttachAsync"/>, then holds the ready signal,
    /// so the bridge sends no <c>slimbridge.ready</c> until
    /// <see cref="SendReadyForConformance"/>. The conformance harness loads
    /// the runner page with the shim first and attaches after it has loaded,
    /// which <see cref="AttachAsync"/> reads as an already loaded page and
    /// would send ready for at once. Not part of the public API.
    /// </summary>
    /// <exception cref="WebView2NotSupportedException">As
    /// <see cref="AttachAsync"/>; the hold ends with the failed attempt.</exception>
    /// <exception cref="InvalidOperationException">As
    /// <see cref="AttachAsync"/>.</exception>
    internal async Task AttachForConformanceAsync(CoreWebView2 webView)
    {
        _readyHeld = true;
        try
        {
            await AttachAsync(webView);
        }
        catch
        {
            _readyHeld = false;
            throw;
        }
    }

    /// <summary>
    /// Conformance testing only: releases the hold set by
    /// <see cref="AttachForConformanceAsync"/> and sends
    /// <c>slimbridge.ready</c> to the page once. Like every bridge method, it
    /// runs on the thread that owns the web view. Not part of the public API.
    /// </summary>
    internal void SendReadyForConformance()
    {
        _readyHeld = false;
        if (_state == State.Attached) _core.SendReady(Send);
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

    /// <summary>
    /// Removes every handler, each on its own: on a Runtime that lacks one of
    /// the interfaces, removing its handler fails too, and must not keep the
    /// others subscribed.
    /// </summary>
    private void RemoveWebHandlers(CoreWebView2 webView)
    {
        IgnoreSdkFailure(() => webView.WebMessageReceived -= OnWebMessageReceived);
        IgnoreSdkFailure(() => webView.ContentLoading -= OnContentLoading);
        IgnoreSdkFailure(() => webView.NavigationCompleted -= OnNavigationCompleted);
        IgnoreSdkFailure(() => webView.NavigationStarting -= OnNavigationStarting);
        IgnoreSdkFailure(() => webView.FrameNavigationStarting -= OnFrameNavigationStarting);
        IgnoreSdkFailure(() => webView.WebResourceResponseReceived -= OnWebResourceResponseReceived);
        // The Page domain stays enabled: the host may use it too.
        if (_frameNavigated is { } frameNavigated)
            IgnoreSdkFailure(() => frameNavigated.DevToolsProtocolEventReceived -= OnFrameNavigated);
        _frameNavigated = null;
    }

    /// <summary>
    /// Whether <paramref name="error"/> is how the WebView2 SDK reports a
    /// failed call or an interface the Runtime lacks. A missing interface is a
    /// <see cref="NotImplementedException"/> in the .NET SDK, and an
    /// <see cref="InvalidCastException"/> (<c>E_NOINTERFACE</c>) in the WinRT
    /// projection.
    /// </summary>
    private static bool IsSdkFailure(Exception error) =>
        error is COMException or NotImplementedException or InvalidCastException;

    private static void IgnoreSdkFailure(Action action)
    {
        try
        {
            action();
        }
        catch (Exception error) when (IsSdkFailure(error))
        {
            // The web view may be gone by now, or never had the interface.
        }
    }

    /// <summary>
    /// Test seam: the shim registration the attach performs, replaced by a
    /// test to make the pending registration fail. Null in normal use, which
    /// is the real <c>AddScriptToExecuteOnDocumentCreatedAsync</c>. Not part
    /// of the public API.
    /// </summary>
    internal Func<CoreWebView2, string, Task<string>>? RegisterShimForTests { get; set; }

    private async Task<string> RegisterShim(CoreWebView2 webView, string shim) =>
        RegisterShimForTests is { } register
            ? await register(webView, shim)
            : await webView.AddScriptToExecuteOnDocumentCreatedAsync(shim);

    /// <summary>Removes the shim script this bridge added, if it has one.</summary>
    private void RemoveShimScript(CoreWebView2 webView)
    {
        if (_shimScriptId == null) return;
        IgnoreSdkFailure(() => webView.RemoveScriptToExecuteOnDocumentCreated(_shimScriptId));
        _shimScriptId = null;
    }

    /// <summary>Posts a message to the page over the string channel.</summary>
    private void Send(string text) => _webView?.PostWebMessageAsString(text);

    /// <summary>
    /// Runs <paramref name="action"/> on the thread that owns the web view:
    /// through its synchronization context when there is one (the UI thread of
    /// a WPF, WinForms, or WinUI 3 app), and directly otherwise.
    /// </summary>
    private void Post(Action action)
    {
        SynchronizationContext? context = _syncContext;
        if (context != null)
        {
            try
            {
                context.Post(_ => action(), null);
            }
            catch (Exception error) when (error is InvalidOperationException or InvalidAsynchronousStateException)
            {
                // The UI thread has ended, as Windows Forms reports it: there
                // is no web view left to act on. The parse worker posts from a
                // pool thread, where the exception would end the process.
            }
        }
        else
        {
            action();
        }
    }

    /// <summary>
    /// Runs the parsing of a message off the thread that owns the web view.
    /// Without a synchronization context there is no way back to that thread,
    /// so the message is parsed in place then.
    /// </summary>
    private void RunParse(Action action)
    {
        if (_syncContext != null) _parseWorker.Run(action);
        else action();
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
        // A document sandboxed by its Content-Security-Policy header into an
        // opaque origin (issue #196) is reported without a source, like a
        // document whose URL has no origin: the core treats it as opaque.
        // So is a document whose classification is unknown — one that
        // committed before its response was seen, or before the bridge
        // attached: its messages are reported without an origin until the
        // next observed navigation classifies a document.
        if (_sandbox.DocumentSandboxed != false) source = null;
        _core.Receive(text, source, Send);
    }

    /// <summary>
    /// Tracks the URL of the top-level navigation in progress, so that the
    /// response handler can recognize the main-frame document's response
    /// (issue #196). Redirects raise this event again with the same
    /// navigation id, so the tracked URL follows the chain to its final URL.
    /// The committed document's state is not reset here: a message from the
    /// document being left, arriving before the navigation commits, keeps
    /// that document's state.
    /// </summary>
    private void OnNavigationStarting(object? sender, CoreWebView2NavigationStartingEventArgs e)
    {
        _sandbox.NavigationStarting(e.NavigationId, e.Uri);
    }

    /// <summary>
    /// Records an iframe's navigation, so that its response is not taken for
    /// the document's when both have the same URL (issue #196).
    /// </summary>
    private void OnFrameNavigationStarting(object? sender, CoreWebView2NavigationStartingEventArgs e) =>
        _sandbox.FrameNavigationStarting(e.Uri);

    /// <summary>
    /// Reads the <c>Content-Security-Policy</c> headers of the main-frame
    /// document's response and records the classification for the document
    /// (issue #196). The event is raised when the response headers have been
    /// read, before the body, but with no ordering guarantee against the other
    /// navigation events: the tracker binds the classification to the
    /// committed document. A response dispatched after the commit is ignored —
    /// the commit ends the tracking, and the API offers no evidence that a
    /// late same-URL response belongs to the top-level navigation. Responses
    /// that are not the document's do not change the state.
    /// </summary>
    private void OnWebResourceResponseReceived(object? sender, CoreWebView2WebResourceResponseReceivedEventArgs e)
    {
        try
        {
            string requestUri = e.Request.Uri;
            // Without a navigation there is no document response to check.
            if (!_sandbox.IsTrackedUrl(requestUri)) return;
            // One pass over the headers: the document's Content-Type, and
            // every Content-Security-Policy value (a response may carry
            // several). Header names are case-insensitive.
            string? contentType = null;
            List<string> policies = new();
            foreach (KeyValuePair<string, string> header in e.Response.Headers)
            {
                if (header.Key.Equals("Content-Security-Policy", StringComparison.OrdinalIgnoreCase))
                {
                    policies.Add(header.Value);
                }
                else if (contentType is null && header.Key.Equals("Content-Type", StringComparison.OrdinalIgnoreCase))
                {
                    contentType = header.Value;
                }
            }
            // Only a document response decides the document's origin: an
            // image or script at the same URL is not the document the shim
            // runs in, and neither is a redirect.
            bool isDocument = contentType is not null && IsHtml(contentType)
                && e.Response.StatusCode is not (301 or 302 or 303 or 307 or 308);
            // The classification is recorded as pending for the document: it
            // takes effect when the document commits (ContentLoading). A
            // response dispatched after the commit is ignored by the tracker.
            _sandbox.Response(requestUri, e.Request.Headers, isDocument ? policies : null);
        }
        catch (COMException)
        {
            // The response may be gone by now; the state keeps what it has.
        }
    }

    /// <summary>
    /// A document committed in some frame (<c>Page.frameNavigated</c>). When
    /// it is the top-level one and its origin is opaque, its messages are
    /// reported without an origin, whatever its response headers were taken to
    /// say (issue #290).
    /// </summary>
    private void OnFrameNavigated(object? sender, CoreWebView2DevToolsProtocolEventReceivedEventArgs e)
    {
        bool opaque;
        try
        {
            opaque = FrameOrigin.IsOpaque(e.ParameterObjectAsJson) == true;
        }
        catch (COMException)
        {
            return;
        }
        if (opaque && _sandbox.OpaqueOriginReported()) _core.DocumentClassification(true, null, Send);
    }

    /// <summary>The MIME type of a <c>Content-Type</c> header value is an HTML document type.</summary>
    private static bool IsHtml(string contentType)
    {
        // The type before any parameter, like "text/html; charset=utf-8".
        string type = contentType.Split(';')[0].Trim();
        return type.Equals("text/html", StringComparison.OrdinalIgnoreCase)
            || type.Equals("application/xhtml+xml", StringComparison.OrdinalIgnoreCase);
    }

    private void OnContentLoading(object? sender, CoreWebView2ContentLoadingEventArgs e)
    {
        // A new main-frame document begins: a new JavaScript context, and a
        // new handshake (spec section 13.4). ContentLoading is raised before
        // any content loads, including the document-start shim scripts, so the
        // new page's hello meets the fresh state, and it is not raised for a
        // same-page navigation (a hash or the history API), which keeps its
        // context and its handshake. Runtime 159 raises it for a page restored
        // from the back/forward cache, whose classification is then unknown
        // (issue #290).
        //
        // The new document's classification takes effect here: the tracker
        // binds the response it recorded to the committed document, or the
        // classification is unknown for the document's whole life — a
        // response dispatched after the commit is ignored, and the previous
        // document's state does not carry over (issue #196). The core judges
        // the new page's messages by the same state: while it is unknown, the
        // page's origin is withheld and its hello's queue waits for the
        // classification.
        _sandbox.ContentLoading(e.NavigationId);
        _core.PageStarted();
        _core.DocumentClassification(_sandbox.DocumentSandboxed, null, Send);
    }

    private void OnNavigationCompleted(object? sender, CoreWebView2NavigationCompletedEventArgs e)
    {
        if (_sandbox.NavigationCompleted(e.NavigationId, e.IsSuccess))
        {
            // A page restored from the back/forward cache: its classification
            // is not known any more (issue #196).
            _core.DocumentClassification(null, null, Send);
        }
        if (!e.IsSuccess) return;
        // The page has loaded and can receive messages: the ready signal
        // (spec section 13.4). A page that answered its hello first is already
        // connected and ignores it; a page whose first hello was lost sends a
        // new one because of it. A conformance hold (AttachForConformanceAsync)
        // keeps it back until the harness releases it.
        if (!_readyHeld) _core.SendReady(Send);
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
    public static bool IsSupported => HasRuntime(null);

    /// <summary>
    /// Whether the SDK finds a WebView2 Runtime: the installed one, or the one
    /// in <paramref name="browserExecutableFolder"/>, which a test sets to an
    /// empty folder. Not part of the public API.
    /// </summary>
    internal static bool HasRuntime(string? browserExecutableFolder)
    {
        try
        {
            return !string.IsNullOrEmpty(CoreWebView2Environment.GetAvailableBrowserVersionString(browserExecutableFolder));
        }
#if SLIMBRIDGE_WINUI
        catch (FileNotFoundException)
#else
        catch (WebView2RuntimeNotFoundException)
#endif
        {
            return false;
        }
    }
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
    /// <c>WebMessageReceived</c>, <c>PostWebMessageAsString</c>,
    /// <c>NavigationCompleted</c>, <c>NavigationStarting</c>,
    /// <c>FrameNavigationStarting</c>, and <c>WebResourceResponseReceived</c>.
    /// </summary>
    internal WebView2NotSupportedException(Exception cause)
        : base(
            "The installed WebView2 Runtime does not support the interfaces the bridge needs; update the WebView2 Runtime",
            cause) { }
}
