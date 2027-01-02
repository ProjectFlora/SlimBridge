# windows

The Windows adapter, built on [WebView2](https://learn.microsoft.com/microsoft-edge/webview2/)
(.NET).

The minimums, the supported hosts, and the project layout below were decided
in [#41](https://github.com/ProjectFlora/SlimBridge/issues/41). The adapter
itself lands in [#42](https://github.com/ProjectFlora/SlimBridge/issues/42)
and later issues of the Windows milestone.

Getting started: [docs/guides/getting-started-windows.md](../docs/guides/getting-started-windows.md).
API reference: [projectflora.github.io/SlimBridge/windows/](https://projectflora.github.io/SlimBridge/windows/).

## Status

The C# core (#42) is implemented here: the solution `dotnet/SlimBridge.slnx`
holds `SlimBridge.Core` (the protocol handling and the JS shim),
`SlimBridge.WebView2` (the transport on `CoreWebView2`, for WPF and WinForms),
and `SlimBridge.WinUI` (the same transport for WinUI 3, #182), with unit tests
and WebView2-backed integration tests. The per-module origin allowlist (#44) is
in place (see [Origins and frames](#origins-and-frames)), and the native-to-JS
delivery (#43) is implemented here too: `Bridge.Emit` and `Bridge.CallAsync`,
gated by the delivery allowlist (#198; see [Native-to-JS
delivery](#native-to-js-delivery)). The conformance suite (#45) runs here too,
on both transports (see [Conformance](#conformance)). The [example
app](../examples/windows/) shows the adapter at work. The packages are on NuGet
as [`SlimBridge.Core`](https://www.nuget.org/packages/SlimBridge.Core) and
[`SlimBridge.WebView2`](https://www.nuget.org/packages/SlimBridge.WebView2)
from 0.5.0, and as `SlimBridge.WinUI` from 1.1.0
([Publishing](#publishing)).

## Protocol versions

This package supports SlimBridge protocol version **1**
(`Bridge.ProtocolVersions` is `[1]`). See
[Protocol versions and package versions](../spec/protocol.md#132-protocol-versions-and-package-versions).

## Origins and frames

The bridge is closed by default. A request reaches a handler only when both
of the following hold:

- It comes from the **top-level document**. WebView2 raises
  `CoreWebView2.WebMessageReceived` only for the top-level document; an
  iframe's `chrome.webview.postMessage` goes to
  `CoreWebView2Frame.WebMessageReceived`, which the bridge does not listen to.
  The shim is injected into iframes too (`AddScriptToExecuteOnDocumentCreatedAsync`
  covers child frames), but an iframe's hello is never answered, so its bridge
  becomes `unavailable` after the handshake wait and its calls reject locally
  with -32004. This holds whatever the iframe's origin. (Android answers a
  subframe's requests with -32000 instead; either way the handler never runs.)
- The document's origin is on the allowlist of the method's **module**, the
  first segment of its name (`math` for `math.add`), set with
  `Bridge.SetAllowedOrigins`:

  ```csharp
  bridge.SetAllowedOrigins("math", AllowedOrigins.Origins("https://app.example"));
  ```

  - The origin is taken from the URL WebView2 reports as the message's
    `Source`: its scheme, host, and port. WebView2 reports only the
    document's URL, not its security origin, so the adapter reads the
    document's response headers to catch the one case where the two differ
    for a top-level document.
  - A top-level document that its server sandboxes with a
    `Content-Security-Policy: sandbox` header (without `allow-same-origin`)
    has an opaque security origin in the browser. The bridge treats it as
    opaque, like the Apple and Android adapters: its messages are reported
    without an origin, so only `AllowedOrigins.AnyOrigin` allows them
    ([#196](https://github.com/ProjectFlora/SlimBridge/issues/196)). A
    `sandbox` directive with `allow-same-origin` keeps the document's
    origin, and only an enforcing response header can sandbox a document:
    a `<meta>` policy and a Report-Only header cannot.
  - The adapter also reads the origin that the browser itself reports for each
    committed document, `securityOrigin` in the DevTools Protocol's
    `Page.frameNavigated` event
    ([#290](https://github.com/ProjectFlora/SlimBridge/issues/290)). An
    opaque one makes the document opaque, whatever its response headers were
    taken to say. It never makes a document plain: up to Chromium 158 the
    field is derived from the document's URL, so there a sandboxed document
    looks like any other. The event does not name its navigation, and nothing
    guarantees the order of these events, so an opaque origin applies to the
    current document and to every navigation in progress. A plain document that
    was loading at that moment is refused until the next navigation. The
    adapter enables the protocol's `Page` domain when it attaches, and leaves
    it enabled when it detaches. A host that uses the protocol through the
    same `CoreWebView2` shares that state: after `Page.disable`, and wherever
    the event is missing, the response headers alone decide.
  - Known limitation: the header check cannot see a document whose response
    the bridge is not told about — one synthesized by a service worker, or
    served from a cache without a response event. Such a document is never
    classified, and is treated as opaque for its whole life: its messages are
    reported without an origin, so only `AllowedOrigins.AnyOrigin` allows its
    calls. Under a nonempty exact-origin delivery allowlist, delivery is held
    rather than refused: events and calls stay in the page's queue and are
    not sent, so a call fails with -32001 (Timeout) at its deadline, not with
    an immediate -32004, and neither is reported as
    `DeliveryOriginNotAllowed` while it waits (see
    [Delivery allowlist](#delivery-allowlist)). `AllowedOrigins.AnyOrigin` delivers
    to it as to any opaque document, without waiting for a classification
    that may never arrive. The response event also has no ordering guarantee
    against document loading: when it is dispatched after the new document
    starts loading (`ContentLoading`), it can no longer classify the document — a response
    that arrives after the commit is ignored, because the event has no
    ordering guarantee and the API offers no evidence that the response
    belongs to the top-level navigation; a same-URL fetch or prefetch would
    otherwise classify the committed document. The document stays unknown for
    its life, like an unclassifiable one's: its messages are reported without
    an origin, and the messages queued for its hello wait for a classification
    under an exact-origin allowlist (`AllowedOrigins.AnyOrigin` delivers to the
    document as an opaque origin's, as described under Delivery). A normal
    page load has its response seen before the commit — a repeated-load check
    on the CI windows job pins that ordering — so this gap stays theoretical.
    Before the commit, only the response to a top-level navigation request
    classifies the document: the browser's `Sec-Fetch-Dest: document` request
    header identifies it, so a fetch, an iframe, or a prefetch of the same URL
    does not. WebView2 reports no `Sec-Fetch-*` headers for virtual hosts,
    requests a service worker handles, and plain `http://` to a host other
    than the local one. There, `Upgrade-Insecure-Requests` identifies a
    navigation. A page of another origin that sets it in a fetch is recognized
    by the `Origin` header. Iframe navigations are counted as they start, and
    as many responses for the same URL are not accepted as evidence that the
    document is plain. If the response to one of them is never reported (the
    iframe was removed while it loaded, for example), a navigation of the page
    to that same URL leaves the new document unknown. So does a form POST from
    another origin to one of these URLs.
    Navigations can overlap, and the response event has no navigation id. A
    commit takes the classification of its own navigation, and a response that
    may belong to another navigation to the same URL is no evidence that the
    document is plain: an older one still waiting for its response, or the
    previous document when it committed without one. In the second case, one
    more reload recovers. A navigation that was aborted does not count: a test
    on the CI windows job pins that WebView2 does not report its response
    later. When several responses match, the sandbox wins, whatever their
    order.
    Accepted limitation: two response events for the same URL have to be
    missing or late in consecutive navigations, and the server has to change
    the `sandbox` directive between them, for a document to be taken as plain
    from another one's response. The event does not identify its navigation,
    so the header check cannot rule that out. It was not observed. From
    Runtime 159 on, the origin the browser reports catches it. It remains on
    older Runtimes, when that report is missing, and until a late one arrives:
    the report has no documented ordering guarantee either, though it came
    before the document's first message in every measured load
    ([#290](https://github.com/ProjectFlora/SlimBridge/issues/290)).
    A page restored from the back/forward cache is unknown until the next
    navigation, or opaque when the browser reports that. WebView2 does not
    restore pages by default; with the browser flag that enables it, Runtime
    159 raised `ContentLoading` for the restored page, which makes it unknown
    from its start, and the page could not exchange messages with the host.
    On a Runtime that raises no `ContentLoading` for a restore, the page
    becomes unknown when its navigation completes, and a message it sends
    before that is judged by the previous page's classification.
  - A document that committed before the bridge attached — a page that loaded
    first, and the bridge attached to it afterwards — is unknown too, until
    the next observed navigation classifies its own document: its navigation
    and response happened before the bridge subscribed, and WebView2 offers
    no API to classify a document after the fact. Its messages are reported
    without an origin (only `AllowedOrigins.AnyOrigin` allows its calls, and
    delivery waits under an exact-origin allowlist), and a later navigation —
    a reload, or any other — recovers it: the new document's response is
    observed, and the page keeps working with exact-origin allowlists.
    Attaching to an already loaded page is therefore for hosts that attach
    before loading or reload after attaching; the page also needs the shim
    the adapter injects at `AddScriptToExecuteOnDocumentCreatedAsync`, which
    an already loaded document does not have. The conformance suite's
    late-attachment case (`attach: afterLoad`) runs against such a document
    with `AllowedOrigins.AnyOrigin` (see
    [Late attachment](../conformance/README.md#late-attachment)).
  - A module without an allowlist, or with an empty one, is not callable from
    any origin. `RemoveAllowedOrigins` closes a module again.
  - Entries are exact origins, written `scheme://host` or `scheme://host:port`
    (a trailing `/` is accepted), with the same rules as the Android and
    Apple adapters: no wildcards, scheme and host compared in lowercase
    (custom schemes included), the scheme's default port optional, IP
    addresses compared in the form the URL Standard serializes them, and
    internationalized host names in their ASCII (`xn--`) form. A page served
    with `SetVirtualHostNameToFolderMapping("app.example", ...)` has the
    origin `https://app.example`.
  - Opaque origins (`about:blank`, `data:`, `file:` with or without a host, a
    page loaded with `NavigateToString`) match no entry. They are reported as
    `null`.
  - `AllowedOrigins.AnyOrigin` opts a module out of the check: any origin, opaque
    ones included, may call it. Use it only for modules that are safe to
    expose to any web content, never for modules that handle credentials or
    tokens.
  - An invalid module name or entry throws `BridgeRegistrationException`
    (`InvalidModule`, `ReservedName` for `slimbridge`, or `InvalidOrigin`),
    and the allowlist does not change.

A refused request is answered with -32000 (`Origin not allowed: <origin>`)
and reported to `OnDiagnostic` (`OriginNotAllowed`). The handler never runs.
The origin check comes after the handshake check and before the method
lookup, so a refused page gets -32000 for methods that do not exist too, and
cannot learn which ones do. The handshake (`slimbridge.hello`) is not subject
to allowlists: the top-level document of any origin connects, and then gets
-32000 for each module that does not allow it.

## Receiving messages

The bridge parses the page's messages on a background thread of its own, and
then handles them, in order, on the thread that owns the WebView2 control.
For that it needs the thread's `SynchronizationContext`, which every supported
[host](#hosts) has (a WinUI 3 app's template installs it); without one, it
parses on the owning thread. If more messages
wait than the limit allows (16 MiB in total, or `MaxMessageSize` if that is
larger, and 65,536 messages), the next message is dropped and reported to
`OnDiagnostic` (`ParseQueueFull`, spec section 10.2).

## Native-to-JS delivery

`Bridge.Emit(eventName, data)` pushes an event into the page, and
`Bridge.CallAsync(method, parameters, timeout, cancellationToken)` runs a
method the page registered and awaits its result. Both build the JSON text in
the core; no JavaScript source string is involved. The payload type is the
core's `JsonValue`, the counterpart of the `JSONValue` the Apple and Android
adapters use: `null` omits an event's `data` member, and `JsonNull.Instance`
sends an explicit `null` (spec section 6).

Calls and events made before the page is known to be connected wait in one
queue and are sent, in order, once it is (spec section 13.6). After every
hello result, the bridge sends the page a `slimbridge.ping` request (spec
section 13.4). The page is known to be connected when it answers with anything
but -32004 (the page's bridge answers -32601), or sends a request or an event
of its own. After a -32004 answer, the bridge asks the page to start its
handshake again, at most 3 times; then queued and new calls fail with -32004,
and events are dropped and reported (`EventDropped`), until the page shows
that it is connected.

A call's timeout runs from when the call was made, even while the request is
still queued (spec section 9.3): it fails with -32001 (Timeout) at the
deadline (30 seconds by default, `TimeSpan.Zero` disables it, and the maximum
is 4,294,967,294 milliseconds - about 49.7 days, the limit of the timer the
timeout runs on; a longer timeout is rejected with
`ArgumentOutOfRangeException` before the call is queued), -32002
(Cancelled) when the caller's `CancellationToken` cancels it, and -32004 (Not
connected) when its page goes away or the bridge detaches. A request or event
over the size or depth limit is not sent: the call faults and `Emit` throws
-32003 (Message too large), and the event is reported to the diagnostics hook
(spec section 10.1).

Delivery goes to the main frame, the only frame the bridge serves:
`CoreWebView2.WebMessageReceived` is raised only for the top-level document,
so an iframe never connects (#44), and `PostWebMessageAsString` delivers to
the top-level document. No `CoreWebView2Frame` targeting is involved.

### Delivery allowlist

Delivery is closed by default too (spec section 12.1): `Emit` and `CallAsync`
deliver to the page only while the page's origin is on the **delivery
allowlist**, set with `Bridge.SetDeliveryAllowedOrigins` (the same
`AllowedOrigins.Origins(...)` / `AllowedOrigins.AnyOrigin` values and entry rules as
a module's allowlist):

```csharp
bridge.SetDeliveryAllowedOrigins(AllowedOrigins.Origins("https://app.example"));
```

A web view can navigate to any origin, and a page it lands on can listen and
handle like any other page, so without this the app's events and calls would
reach a page the app does not control:

- A refused `CallAsync` faults with -32004 (`Not connected: the page's origin
  is not allowed for delivery`): the request is never sent to the page.
- A refused `Emit` is dropped: the event never reaches the page.
- Both are reported to `OnDiagnostic` (`DeliveryOriginNotAllowed`), with the
  page's origin. An event or call that `OnDiagnostic` itself makes while it
  handles that report (for example, to show diagnostics in the web UI) is
  refused the same way but not reported again, so the hook cannot reenter
  itself without end.

The page's origin is that of the top-level document that completed the page's
handshake, taken from its hello's `Source` like a request's origin (so a
sandboxed top-level document's opaque origin, as described above, gates
delivery here too). A document whose CSP classification is unknown — one that
committed before its response was seen, or before the bridge attached — has
its delivery origin withheld, and whether delivery waits for the classification
depends on the allowlist: one that does not allow an opaque origin but can
still make delivery eligible once the origin is known — a nonempty set of
exact origins — refuses the withheld origin, so the messages wait in the
page's queue — those queued before the hello and those made after it, in one
order — and a classification then records the origin (or keeps the document
opaque) and flushes them; a classification that never arrives leaves the
document withheld for its whole life (fail-closed), and a response dispatched
after the commit cannot classify the document at all (it is ignored, as
described above), so under an exact-origin allowlist the hold ends only with
a new document, a change of the allowlist, or a close. Delivery that is
closed — no allowlist, or after `RemoveDeliveryAllowedOrigins` — never waits
for the classification, and neither does an explicitly empty list of exact
origins: it allows no origin, so no classification could make delivery
eligible under it either. The gate refuses the messages at once in both
cases, like any closed delivery's, and a response that never arrives strands
nothing.
`AllowedOrigins.AnyOrigin` allows the withheld origin, so delivery does not wait for
a classification that may never arrive: the document is delivered to as an
opaque origin's for its whole life, like a classified sandboxed one's — the
queue is flushed once the page is known to be connected, and later messages pass the gate as any message's —
and one that arrives late changes nothing about what the page already
received. Switching the allowlist to one that decides delivery without the
withheld origin — one that allows an opaque origin, or an explicitly empty
list that allows no origin — drains the held queue on the spot: the messages
already waiting go first, in the order the queue kept, each checked against
the new rule (an empty list refuses them, like a closed delivery's) and a
queued call whose deadline elapsed or that was cancelled settled instead of
sent — a classification that never arrives cannot strand the page's messages.
A switch to a nonempty exact-origin rule keeps the hold until the
classification settles it. A document with an opaque origin is allowed only by
`AllowedOrigins.AnyOrigin`. The check applies where a message is sent: a queued
message is checked when the queue flushes, so an allowlist set later still covers it, and changing the allowlist
applies to the next message sent. `RemoveDeliveryAllowedOrigins` closes
delivery again, settling or dropping the messages the hold had left in the
queue. A navigation starts a new page: the messages queued for the old page
settle or drop as it goes away, and delivery to the new page follows its own
origin.

The handshake is not gated: the `slimbridge.hello` result and
`slimbridge.ready` are delivered for any origin, so a page of any origin can
complete the handshake and use the modules whose allowlists allow it, while
the app's own events and calls stay out of its reach. Responses to the page's
requests are not gated either.

One limitation, which the spec permits where a transport cannot bind a
delivery to a document (spec section 12.1): the check uses the origin the
bridge recorded for the page, and the bridge learns of a new document from
`CoreWebView2.ContentLoading`, which is raised after the navigation has
committed. `PostWebMessageAsString` delivers to whatever top-level document
is current, so a message the app sends in the moment between a navigation
committing and `ContentLoading` reaching the bridge is still checked against
the page it left, and can reach the new page. The new page's bridge drops
application events it receives before its handshake completes, and answers
such calls with -32004, so its listeners and handlers never run for them.

**Breaking change (0.x):** before #198, `Emit` and `CallAsync` delivered to
any page that completed the handshake. An app that sends native-to-JS
messages now sets the delivery allowlist to the origins its pages use.

## Conformance

[`ConformanceTests`](dotnet/tests/SlimBridge.Conformance.Tests/ConformanceTests.cs)
runs the shared [conformance suite](../conformance/README.md) against this
adapter: the runner page (`conformance/runner/`) in a real WebView2, with the
adapter and the [native test API](../conformance/README.md#native-test-api)
(`ConformanceNative`) as the native side. It needs Windows and the WebView2
Runtime (`windows-latest` in CI).

```sh
cd windows/dotnet
# Point SLIMBRIDGE_CONFORMANCE_REPORT at the file to write the report to,
# then run the suite (PowerShell: $env:SLIMBRIDGE_CONFORMANCE_REPORT = ...):
dotnet test tests/SlimBridge.Conformance.Tests
```

[`SlimBridge.WinUI.Conformance`](dotnet/tests/SlimBridge.WinUI.Conformance/Program.cs)
runs the same suite against `SlimBridge.WinUI`, in a WinUI 3 app on its
`WebView2` control. It is an app instead of a test project, because WinUI 3
needs its own process. It writes its report to the same variable's file, with
the platform `windows-winui`, and exits with 1 when a case fails:

```sh
dotnet run --project tests/SlimBridge.WinUI.Conformance
```

Both runners share the harness, and differ in the host that creates the web
views (`IConformanceHost`).

The harness (`ConformanceHarness`) serves the runner directory through a
WebView2 virtual host mapping, at `https://app.example`. On WebView2 the
platform channel exists from the start, so for an `afterLoad` case it loads
the page with the adapter's shim but without the adapter, attaches the adapter
with its `slimbridge.ready` held back (`Bridge.AttachForConformanceAsync` and
`SendReadyForConformance`, test-only hooks) once the page has loaded, waits
for the case transport to find the channel, and then releases the ready
signal. That is the WebView2 analogue of the Apple adapter's `sendReady()`
hold. For an `afterLoad` case the native test API allows
`AllowedOrigins.AnyOrigin` for the conformance module and delivery: the document
committed before the attach is unknown until the next observed navigation
(issue #196), so no exact origin can match it.

The suite offers neither the `nativeEvents` nor the `nativeVersions`
[capability](../conformance/README.md#capabilities): the adapter has no native
event listener and a fixed `[1]` version list, so the cases that require them
are reported `skipped`. The `ci-conformance` workflow runs the suite, validates
the report, and fails on any failed case.

## Minimums

| Requirement | Minimum |
| --- | --- |
| .NET | 10 (`net10.0-windows` for `SlimBridge.WebView2`, `net10.0-windows10.0.19041.0` for `SlimBridge.WinUI`, `net10.0` for the core) |
| Windows | Windows 10 22H2, Windows 11 |
| `Microsoft.Web.WebView2` (SDK) | 1.0.4370.26 |
| Windows App SDK (WinUI 3 only) | No fixed version: the adapter does not depend on it. CI tests with 2.7.2 |
| WebView2 Runtime | No fixed version: the adapter checks the Runtime's features at run time and refuses to attach without them |

### .NET 10

- .NET 8 (LTS) and .NET 9 (STS) reached end of support on November 10, 2026,
  and no longer get security fixes. .NET 10 is the LTS release supported until
  November 2028. The bridge exposes native functionality to web content, so it
  does not support runtimes that no longer get security fixes. This is the
  same rule as the Apple and Android minimums
  (see [Supported platforms](../README.md#supported-platforms))
- Rejected: `net8.0-windows` (already out of support), and an extra `net462`
  target for .NET Framework apps. .NET Framework would reach more existing
  WPF and WinForms apps, but adds a second runtime to test and restricts the
  language and the APIs the code can use

The target follows the .NET support lifecycle, so it is rechecked before
each major or minor release and whenever the oldest supported LTS release changes.

### Windows 10 22H2 and Windows 11

- The bridge's security depends on the WebView2 Runtime, which updates
  independently of the OS, as the Android System WebView does on Android.
  Microsoft keeps updating the WebView2 Runtime (and Microsoft Edge) on
  Windows 10 22H2 until at least October 2028, without the Extended Security
  Updates (ESU) program
- Rejected: Windows 11 only. It also excludes Windows 10 devices whose
  WebView2 Runtime still gets security fixes

Windows 10 itself no longer gets OS security updates outside ESU. Keep both
Windows and the WebView2 Runtime up to date. This minimum is rechecked before
each major or minor release, and before October 2028.

### WebView2 Runtime: feature check, fail closed

The WebView2 Runtime is Evergreen: it updates on its own, apart from the app
and the OS, and an app can also ship a Fixed Version Runtime. A minimum
Runtime version would not tell whether the interfaces the adapter needs are
there, so the adapter checks the features instead:

- Attaching to a Runtime that lacks an interface the adapter needs throws a
  dedicated exception, and leaves nothing attached. A static `IsSupported`
  check, which is `false` when no Runtime is installed, lets the app decide on a
  fallback first, like `Bridge.isSupported()` on Android. The exact list of
  interfaces is part of the core implementation (#42)
- The adapter never falls back to a channel that does not report the sender's
  origin (such as host objects), so the origin allowlist is always enforced
- Rejected: comparing the Runtime's version string with a minimum. It does not
  match feature availability, and Fixed Version distribution makes it less
  meaningful

The oldest Runtime that passes the check is Chromium 86, the first GA Runtime
(86.0.616.0; the stable Evergreen release is 86.0.705.50, Jan. 25, 2021): the
interfaces the adapter needs are all part of the GA API set — the first GA
Release SDK is 1.0.622.22 (Oct. 19, 2020) and using the GA APIs requires
Runtime 86.0.616.0 or later
([WebView2 versioning](https://learn.microsoft.com/en-us/microsoft-edge/webview2/concepts/versioning))
— so no Runtime before 86 can pass
([#181](https://github.com/ProjectFlora/SlimBridge/issues/181)). The shim runs
on Chromium 85 and later (see
[Supported engines](../js/README.md#supported-engines)), so every Runtime the
adapter accepts can run it, and no Runtime version floor is needed. Recheck
this floor when #42's interface list changes.

### `Microsoft.Web.WebView2` 1.0.4370.26

The adapter depends on `Microsoft.Web.WebView2`, the platform's standard
WebView2 SDK, which the "no third-party runtime dependencies" rule allows (like
`androidx.webkit` on Android). 1.0.4370.26 was the current stable release
when this was decided. The adapter requires version 1.0.4370.26 or later, and
an app may use a newer one. If an app directly references an older version,
update that reference to meet the adapter's minimum: NuGet prefers the app's
direct reference and reports a package downgrade. The core has no
dependencies.

## Hosts

| Host | Support |
| --- | --- |
| WPF | Supported (`SlimBridge.WebView2`) |
| WinForms | Supported (`SlimBridge.WebView2`) |
| WinUI 3 | Supported (`SlimBridge.WinUI`, [#182](https://github.com/ProjectFlora/SlimBridge/issues/182)) |
| Native C++ (Win32, MFC, ATL) | Planned: [#359](https://github.com/ProjectFlora/SlimBridge/issues/359) (see [Native C++](#native-c)) |

The adapter works on `CoreWebView2`, not on a UI control: the app passes the
control's `CoreWebView2` once `EnsureCoreWebView2Async` has completed. WPF and
WinForms share the same `CoreWebView2` type from `Microsoft.Web.WebView2`, so
one adapter serves both.

WinUI 3 does not. Its `CoreWebView2` is the WinRT projection: a different .NET
type with the same API surface (see
[microsoft/microsoft-ui-xaml#5689](https://github.com/microsoft/microsoft-ui-xaml/issues/5689)),
so one assembly cannot accept both. The package is therefore split:

- **`SlimBridge.Core`** (`net10.0`, no dependencies): the protocol handling,
  the origin checks, the size limits, and the JS shim. It does not depend on
  WebView2 or on Windows, so its unit tests can also run elsewhere
- **`SlimBridge.WebView2`** (`net10.0-windows`): the transport on the
  `Microsoft.Web.WebView2` `CoreWebView2`, for WPF and WinForms
- **`SlimBridge.WinUI`** (`net10.0-windows10.0.19041.0`): the transport on the
  WinRT `CoreWebView2`, for WinUI 3

`SlimBridge.WinUI` compiles the sources of `SlimBridge.WebView2`, so the two
have the same API and the same origin checks. `SLIMBRIDGE_WINUI` marks the few
places where the SDKs differ: the namespace, and the exception for a missing
Runtime. The integration tests are shared in the same way
(`SlimBridge.WinUI.Tests`).

`SlimBridge.WinUI` does not depend on the Windows App SDK. The WinRT type it
needs is in `Microsoft.Web.WebView2` too, which the Windows App SDK itself
depends on, so the app chooses its Windows App SDK version. Rejected: a
dependency on `Microsoft.WindowsAppSDK.WinUI`. Each release of that SDK is
supported for about a year, so the adapter would push SDK updates on apps and
have a minimum to keep current.

The boundary between the core and an adapter stays internal: the core grants
its adapters access with `InternalsVisibleTo`, and each adapter depends on the
exact same core version (all packages ship with one version). No transport
abstraction becomes public API.

Rejected:

- One package now, split when WinUI 3 is added: a split after publishing
  changes the package IDs that apps reference
- The core and both adapters in the first release: nearly doubles the work of
  the Windows milestone, and adds a Windows App SDK dependency before there is
  demand for it
- WPF and WinForms only, with WinUI 3 excluded for good: saves nothing now,
  since the split keeps the WinUI 3 adapter small
- One package with both a `net10.0-windows` and a `net10.0-windows10.0.x`
  asset: a WPF app with a `windows10.0.x` target framework would get the
  WinUI 3 asset

### Native C++

Native C++ apps use the COM `ICoreWebView2` and cannot use the .NET core
directly. They get a separate C++ implementation under `windows/cpp/`
(decided in [#183](https://github.com/ProjectFlora/SlimBridge/issues/183),
in progress in [#359](https://github.com/ProjectFlora/SlimBridge/issues/359)).
Until it is complete, native C++ is not supported. So far, `windows/cpp/` has
the JSON value type, parser, and writer
([#364](https://github.com/ProjectFlora/SlimBridge/issues/364)).

- It works in pure native apps: they do not need the .NET runtime or `/clr`
- The accepted cost is a second implementation of the protocol on Windows,
  with its own JSON parsing and its own conformance runner. It must pass the
  same conformance suite and keep the same security behavior as the .NET
  adapter
- The API is C++17 and is compiled in the app's own build, so it promises
  source compatibility only. The toolsets are v143 (Visual Studio 2022) and
  v145 (Visual Studio 2026), for x86, x64, and ARM64
- The JSON parser is our own. `Windows.Data.Json` keeps the last of two members
  with the same name without an error, and the spec requires receivers to
  detect them ([section 2](../spec/protocol.md#2-framing))
- C++ apps on WinUI 3 are a separate issue
  ([#369](https://github.com/ProjectFlora/SlimBridge/issues/369))

Rejected:

- C++/CLI interop with the .NET adapter. The path works: in a local test, a
  Win32 app passed its `ICoreWebView2` to a `/clr:netcore` DLL, which wrapped
  it with `CoreWebView2.CreateFromComICoreWebView2` and attached
  `SlimBridge.WebView2`. But every app would need the .NET 10 runtime. It
  would also have to supply a `SynchronizationContext`, which a Win32 message
  loop does not have and the adapter needs to return to the UI thread, and
  C++/CLI cannot set the `init` properties of `Bridge.Options`
- No support: native apps would have no bridge to use

## Project layout

```
windows/
├── README.md
├── cpp/                            # the native C++ adapter (#359, in progress)
│   ├── include/slimbridge/         # the public headers
│   ├── api/                        # the public API listing (docs/public-api.md)
│   ├── src/
│   ├── tests/
│   └── fuzz/
└── dotnet/                         # every .NET project
    ├── SlimBridge.slnx
    ├── src/
    │   ├── SlimBridge.Core/        # net10.0, no dependencies
    │   │   └── Resources/slimbridge.js   # the JS shim (generated), an embedded resource
    │   ├── SlimBridge.WebView2/    # net10.0-windows, WPF and WinForms
    │   └── SlimBridge.WinUI/       # net10.0-windows10.0.19041.0, WinUI 3 (the sources of SlimBridge.WebView2)
    └── tests/
```

- `windows/dotnet/` holds the .NET solution and its projects, and
  `windows/cpp/` the native implementation (#359)
- The root namespaces are `ProjectFlora.SlimBridge` (core),
  `ProjectFlora.SlimBridge.WebView2`, and `ProjectFlora.SlimBridge.WinUI`
  (adapters), following the .NET
  Company.Product convention
- The NuGet package IDs are `SlimBridge.Core` and `SlimBridge.WebView2`
  (decided in
  [#46](https://github.com/ProjectFlora/SlimBridge/issues/46); see
  [Publishing](#publishing)), and `SlimBridge.WinUI` (#182)
- Each package lists its public API in `PublicAPI.Shipped.txt`, and
  `dotnet build` fails when the two differ
  ([docs/public-api.md](../docs/public-api.md))

## Building the C++ adapter

It needs Visual Studio with the "Desktop development with C++" workload, and
CMake, which the workload includes. From the repository root:

```sh
cmake -S windows/cpp -B windows/cpp/build
cmake --build windows/cpp/build --config Debug
ctest --test-dir windows/cpp/build -C Debug --output-on-failure
```

- `-A x64`, `Win32`, or `ARM64` selects the architecture, and `-T v143` the
  Visual Studio 2022 toolset
- `-DSLIMBRIDGE_ASAN=ON` builds with AddressSanitizer. Use it with
  `--config RelWithDebInfo`
- [`ci/fuzz.sh`](cpp/ci/fuzz.sh) fuzzes the JSON parser, and
  [`ci/check-format.sh`](cpp/ci/check-format.sh) checks the format
- After a change to the public headers, update
  [`api/slimbridge.api.txt`](cpp/api/slimbridge.api.txt)
  ([docs/public-api.md](../docs/public-api.md#c-the-listing-from-the-headers))

## JS shim

[`dotnet/src/SlimBridge.Core/Resources/slimbridge.js`](dotnet/src/SlimBridge.Core/Resources/slimbridge.js)
is the injectable JS shim, generated from [`js/`](../js/) — do not edit
it by hand. After changing `js/`, run `npm run build:shim` (or
`npm run build`) in `js/` and commit the updated copies; CI fails when a copy
is stale. See [Injectable shim](../js/README.md#injectable-shim).
The core embeds it as a resource, and the adapter injects it with
`AddScriptToExecuteOnDocumentCreatedAsync`.

## Publishing

The three projects publish to NuGet as `SlimBridge.Core`,
`SlimBridge.WebView2`, and `SlimBridge.WinUI` (the package IDs were decided in
[#46](https://github.com/ProjectFlora/SlimBridge/issues/46)): the core
(`net10.0`, no dependencies), the WebView2 transport
(`net10.0-windows`), and the WinUI 3 transport
(`net10.0-windows10.0.19041.0`). The first two are on NuGet from 0.5.0
(milestone M5), the third from 1.1.0, and every release publishes them with
the repository version, per
[Versioning and releases](../CONTRIBUTING.md#versioning-and-releases). For
this package:

1. The release's version bump sets `Version` in
   [`Directory.Build.props`](dotnet/Directory.Build.props), together with the
   other packages' versions.
2. The merge commit gets the tag `nuget-v{version}`, for example
   `nuget-v0.5.0`, next to the tags of the other packages. The `nuget-`
   prefix separates this package's tags from theirs.
3. The
   [`release-nuget.yml`](../.github/workflows/release-nuget.yml) workflow
   verifies that the tag matches the recorded version, builds and tests the
   solution, packs every project into a `.nupkg` and a `.snupkg` symbol
   package, pushes them to NuGet, and creates the GitHub Release
   `slimbridge {version} (Windows)`.
4. The [`ci-windows.yml`](../.github/workflows/ci-windows.yml) workflow
   dry-runs the publish on every change: it packs every project, verifies
   the package contents, and pushes the packages to a local folder feed. No
   credentials are involved.

Each package carries its own readme, which nuget.org shows on the package
page: [`SlimBridge.Core/README.md`](dotnet/src/SlimBridge.Core/README.md),
[`SlimBridge.WebView2/README.md`](dotnet/src/SlimBridge.WebView2/README.md), and
[`SlimBridge.WinUI/README.md`](dotnet/src/SlimBridge.WinUI/README.md),
packed through `PackageReadmeFile`. They are written for app developers, not
contributors, and use absolute links only, because nuget.org does not resolve
relative ones. The dry-run checks that every package contains its readme.

Each package also carries the repository's root [`LICENSE`](../LICENSE) at
the package root, as Apache-2.0 Section 4(a) asks (#241), next to the
`Apache-2.0` license expression nuget.org shows. The projects pack the root
file, so there is no copy to keep in sync; the dry-run and the release
workflow fail if a package lacks it or carries a different text.

### Signing

The packages carry no Authenticode or trusted-signing certificate for the
first release (decision in
[#46](https://github.com/ProjectFlora/SlimBridge/issues/46)). They ship
symbol packages (`.snupkg`) with Source Link, so NuGet can serve sources for
debugging, but the assemblies themselves are unsigned: tools that check an
Authenticode signature, such as some application-control policies, see
unsigned DLLs. Code signing is tracked in
[#209](https://github.com/ProjectFlora/SlimBridge/issues/209); adding it
later does not change the package IDs or the workflow shape.

### Before the first publish

The first `nuget-v*` tag needs, once:

- A [nuget.org](https://www.nuget.org) account that owns the
  `SlimBridge.Core` and `SlimBridge.WebView2` package IDs. A NuGet ID cannot
  be reused or renamed after its first publish, which is why #46 decided the
  IDs before shipping
- A [Trusted Publishing](https://learn.microsoft.com/en-us/nuget/nuget-org/trusted-publishing)
  policy on nuget.org, so that no long-lived API key is stored: the release
  workflow exchanges its GitHub OIDC token for a temporary API key, valid
  for one hour, through the `NuGet/login` action. The policy is owned by
  the account that owns the package IDs (the `ProjectFlora` organization),
  covers `SlimBridge.*` with the scope "Push new packages and package
  versions", and names the repository owner `ProjectFlora`, the repository
  `SlimBridge`, the workflow file `release-nuget.yml`, and the environment
  `nuget`. The policy stays active only while the member who created it
  belongs to the organization
- The `nuget` environment in this repository's settings: deployable only
  from `nuget-v*` tags, with a required reviewer who approves the publish
  job before it runs (the same settings as the `npm` environment of the JS
  package). The Trusted Publishing policy accepts only tokens from this
  environment
- The organization-level Actions secret `NUGET_USER`: the nuget.org profile
  name of the member who created the policy (not the organization name).
  The release workflow passes it to `NuGet/login` as `user`

### If a publish fails

NuGet does not overwrite a published package version. Re-run the failed
workflow: the push uses `--skip-duplicate`, so the packages that already
landed are skipped and the failed one is pushed again. The re-run requests
a new temporary API key, so the one-hour limit of the earlier key does not
matter. A package published
with the wrong contents cannot be replaced at the same version: unlist it on
nuget.org and publish a corrected version. This is why the dry-run above
verifies the package contents before any real publish.
