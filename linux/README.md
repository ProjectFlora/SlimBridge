# linux

The Linux adapter, built on [WebKitGTK](https://webkitgtk.org/), in C.

The language, the WebKitGTK APIs, the minimum, and the project layout below
were decided in [#48](https://github.com/ProjectFlora/SlimBridge/issues/48).

Getting started: [docs/guides/getting-started-linux.md](../docs/guides/getting-started-linux.md).
API reference: [projectflora.github.io/SlimBridge/linux/](https://projectflora.github.io/SlimBridge/linux/).

## Status

The adapter is implemented here
([#49](https://github.com/ProjectFlora/SlimBridge/issues/49)): requests from
the page, events and calls to the page, the handshake, size and depth limits,
and the handling of malformed messages, over a transport that knows the origin
of the document that sent each message (see [Transport](#transport)), with
the per-module origin allowlist and the delivery allowlist
([#50](https://github.com/ProjectFlora/SlimBridge/issues/50); see
[Origins and frames](#origins-and-frames)). It ships as source from 0.6.0:
there is no registry for a C library, so each `v{version}` tag is a release, and
[`meson.build`](meson.build) records the version like the other packages that
do (see [Versioning and releases](../CONTRIBUTING.md#versioning-and-releases)).
The shared conformance suite runs against it in a real `WebKitWebView` in CI
([#51](https://github.com/ProjectFlora/SlimBridge/issues/51); see
[Conformance suite](#conformance-suite)). The example app
([#52](https://github.com/ProjectFlora/SlimBridge/issues/52)) lives under
[`examples/linux/`](../examples/linux/) and builds as a target of this
project (see [Building and testing](#building-and-testing)).

The adapter supports protocol version 1
(`slim_bridge_get_protocol_versions()`).

## Usage

```c
#include <slimbridge/slimbridge.h>
#include <webkit/webkit.h>   /* or <webkit2/webkit2.h> for webkit2gtk-4.1 */

static void
take_photo (SlimBridgeBridge *bridge, SlimBridgeInvocation *invocation, gpointer user_data)
{
  /* slim_bridge_invocation_get_params (invocation) is the JSON text of params. */
  slim_bridge_invocation_return_result (invocation, "{\"uri\":\"file:///tmp/photo.jpg\"}");
}

static const char *const app_origins[] = { "https://app.example", NULL };

SlimBridgeBridge *bridge = slim_bridge_bridge_new ();
slim_bridge_bridge_register_method (bridge, "camera.takePhoto", take_photo, NULL, NULL, &error);
/* Closed by default: which origins may call camera, and which pages the
 * app's events and calls reach. */
slim_bridge_bridge_set_allowed_origins (bridge, "camera", app_origins, &error);
slim_bridge_bridge_set_delivery_allowed_origins (bridge, app_origins, &error);
if (!slim_bridge_bridge_attach (bridge, web_view, &error))
  g_warning ("No bridge: %s", error->message);
webkit_web_view_load_uri (web_view, "https://app.example/");

slim_bridge_bridge_emit (bridge, "network.statusChanged", "{\"online\":false}", &error);
slim_bridge_bridge_call (bridge, "page.getScrollPosition", NULL, -1, NULL, on_scroll_position, NULL);
```

The page uses the injected shim (`SlimBridge.bridge`, see
[`js/README.md`](../js/README.md#the-pages-bridge)).

- **JSON text in and out**: params, results, error data, and event data are
  JSON text, so an app uses whatever JSON library it already has
  (json-glib, PyGObject's `json`, GJS's `JSON`). The bridge checks every text
  with its own parser before it is sent: a text that is not valid JSON, is not
  valid UTF-8, has duplicate member names, or nests too deep is refused
- **`SlimBridgeBridge`**: `slim_bridge_bridge_new()`; construct-only
  properties `max-message-size` (1 MiB, the default and the minimum) and
  `injects-shim` (`TRUE`; set it to `FALSE` when the page bundles the
  `slimbridge` package); the `diagnostic` signal (`SlimBridgeDiagnosticKind`,
  message)
- **`slim_bridge_bridge_attach()`** adds the bridge's scripts and handler to the
  web view's user content manager. Attach before loading: a page that has
  already loaded does not get the scripts until it reloads. A bridge attaches
  once, and a user content manager serves one bridge at a time.
  `slim_bridge_bridge_detach()` (also run by dispose) removes them; calls still
  waiting are rejected with -32004
- **Methods** (`slim_bridge_bridge_register_method()`): the handler receives a
  `SlimBridgeInvocation` (transfer full) and answers it once, now or later,
  with `slim_bridge_invocation_return_result()` (`NULL` is `null`) or
  `slim_bridge_invocation_return_error()`. An invocation released without an
  answer is answered with -32603 and reported. `get_params` is `{}` when the
  request has no params; `get_origin` is the origin of the sending document.
  A handler that unregisters its own method, or detaches the bridge, while it
  runs keeps its `user_data` for the rest of that call, and the `destroy`
  notify runs after the call returns
- **Origin allowlists** (see [Origins and frames](#origins-and-frames)):
  `slim_bridge_bridge_set_allowed_origins()` (a `NULL`-terminated array of
  origins; `NULL` or empty allows none), `_allow_any_origin()`, and
  `_remove_allowed_origins()` decide which origins may call a module's
  methods. `slim_bridge_bridge_set_delivery_allowed_origins()`,
  `_allow_delivery_to_any_origin()`, and `_remove_delivery_allowed_origins()`
  decide which pages the app's events and calls reach. A module name that is
  not one lowerCamelCase segment fails with `SLIM_BRIDGE_ERROR_INVALID_MODULE`,
  `slimbridge` with `SLIM_BRIDGE_ERROR_RESERVED_NAME`, and an entry that is not
  an origin with `SLIM_BRIDGE_ERROR_INVALID_ORIGIN`; the allowlist does not
  change then
- **Events** (`slim_bridge_bridge_emit()`): `NULL` data sends an event without
  `data`, `"null"` an explicit null (spec section 6). Events emitted before the
  page is known to be connected wait, and are sent in order once it is. Calls
  do the same. After every hello result, the bridge sends the page a
  `slimbridge.ping` request (spec section 13.4). The page is known to be
  connected when it answers with anything but -32004 (the page's bridge answers
  -32601), or sends a request or an event of its own. After a -32004 answer, the
  bridge asks the page to start its handshake again, at most 3 times; then
  queued and new calls fail with -32004, and events are dropped and reported
  (`SLIM_BRIDGE_DIAGNOSTIC_EVENT_DROPPED`), until the page shows that it is
  connected
- **Calls** (`slim_bridge_bridge_call()` and `_finish()`): `timeout_ms` -1 is
  the default of 30 seconds and 0 disables it; a `GCancellable` cancels the call
  (-32002). A failure is a `GError` in `SLIM_BRIDGE_PROTOCOL_ERROR` whose code is
  the page's error code or the spec's (-32001, -32002, -32003, -32004); the
  error's `data`, if any, comes back as JSON text through `error_data`
- **Errors**: `SLIM_BRIDGE_ERROR` for mistakes in using the API (invalid or
  reserved names, a handler registered twice, invalid JSON, attaching twice, a
  WebKitGTK below the minimum); `SLIM_BRIDGE_PROTOCOL_ERROR` for protocol
  outcomes, with the spec's codes (`SlimBridgeProtocolError`)
- **JS-to-native events** are dropped as events without a listener; as on
  Windows, there is no API for them yet

### Threads

The bridge belongs to the thread whose thread-default main context was
current when it was created (the GTK main thread). Use it there; its call
callbacks run there. The only exception is the answer of an invocation:
`slim_bridge_invocation_return_result()` and `_return_error()` may be called
from any thread, and the answer is sent from the bridge's main context.

The bridge parses the page's messages on a background thread of its own, and
then handles them, in order, on its main context. If more wait than the limit
allows (16 MiB in total, or `max-message-size` if that is larger, and 65,536
messages), the next message is dropped and reported
(`SLIM_BRIDGE_DIAGNOSTIC_PARSE_QUEUE_FULL`, spec section 10.2).

## Transport

WebKitGTK's script message API passes only the message's value: it does not
say which frame sent it, or from which origin (WKWebView has
`WKScriptMessage.frameInfo`, and WebView2 has the message's `Source`). A
handler in the page's script world would let every frame, of any origin, post
to it. The adapter therefore uses three scripts, all in the top frame only, at
document start:

| Script | World | Role |
| --- | --- | --- |
| Relay ([`src/resources/relay.js`](src/resources/relay.js)) | The isolated world `slimbridge` | Holds the only access to the script message handler `slimbridge`, which is registered in that world alone. It makes a random token for its document, and posts each message as `{token, origin, text}`, with the origin it reads in its own world (`self.origin`, which page scripts cannot redefine; `null` for an opaque origin) |
| Facade ([`src/resources/facade.js`](src/resources/facade.js)) | The page's world | Defines `window.webkit.messageHandlers.slimbridge`, so the shim's `webkit` transport works unchanged, and passes messages to and from the relay |
| Shim ([`src/resources/slimbridge.js`](src/resources/slimbridge.js)) | The page's world | The page's bridge, unless `injects-shim` is `FALSE` |

- The facade and the relay exchange the JSON text of each message through
  `CustomEvent`s on the document, which only scripts with access to the top
  document can dispatch. `window.postMessage` is not used: any frame can post
  to a window. Each side announces itself, so a message sent before the other
  side listens waits instead of being lost
- **Native to JS**: the bridge calls a fixed function in the relay's world with
  `webkit_web_view_call_async_javascript_function()`, with the message's text
  and the expected token as arguments, so no JavaScript source is built from
  data. The relay delivers only when the token is its own: a message can never
  reach a document it was not meant for, which closes the window spec section
  12.1 describes for transports that cannot bind a delivery to a document. A
  call whose request is refused or fails to arrive is rejected with -32004; a
  failed event is reported (`SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ERROR`)
- **Pages**: a committed main-frame load (`WEBKIT_LOAD_COMMITTED`) ends the
  current page: its calls are rejected with -32004 and its queued events are
  dropped (spec section 13.6). The first commit after the attach ends no
  page: what the app sent right after starting the first load stays queued for
  that document. Every later commit ends the page before it, even one whose
  document never announced itself. The new document's relay announces its token at
  document start, and once the token is confirmed (see below), the bridge sends
  `slimbridge.ready` (spec section 13.4). A message with any other token is dropped and reported
  (`SLIM_BRIDGE_DIAGNOSTIC_STALE_DOCUMENT`)
- **Back/forward cache**: a page restored from the cache keeps its JavaScript
  context and its connected shim. Its relay announces its old token again on
  `pageshow`, and the bridge gives the page back the protocol version of its
  handshake (it keeps those of the last 16 pages), so the page keeps working.
  A page that was not yet known to be connected when it left is checked again.
  Calls that were waiting when it left were rejected then
- **Web views sharing a user content manager** (for example views created
  with a related view): the scripts and the handler belong to the manager, so
  every such view gets them. When a relay announces a token, the bridge asks
  the attached view's relay for its token, and adopts it only if they match;
  messages that arrive meanwhile wait (up to 64). The other views' messages are
  dropped and reported (`SLIM_BRIDGE_DIAGNOSTIC_STALE_DOCUMENT`), and their
  pages never connect
- **Frames**: an iframe has no facade, no relay, and no shim, and cannot reach
  the handler, whatever its origin. A same-origin iframe can script its parent,
  as it can on every platform; its messages then count as the top document's,
  with the top document's origin
- The handler is registered without a reply: answers come back as messages,
  like everything else the native side sends

## Origins and frames

The bridge is closed by default. A request reaches a handler only when both
of the following hold:

- It comes from the **top frame**. Subframes cannot reach the handler at all
  (see [Transport](#transport)), so there is no subframe request to refuse
- The origin of the document that sent it, as its relay reads it, is on the
  allowlist of the method's **module**, the first segment of its name
  (`camera` for `camera.takePhoto`)
  - A module without an allowlist, or with an empty one, is not callable from
    any origin
  - Entries are exact origins, written `scheme://host` or
    `scheme://host:port` (a trailing `/` is accepted). There are no
    wildcards: `https://app.example` does not allow `http://app.example`,
    `https://www.app.example`, or `https://app.example:8443`. Scheme and host
    are compared in lowercase, and the scheme's default port (80 for `http`
    and `ws`, 443 for `https` and `wss`) may be written or left out. Custom
    schemes (such as `app://local`, registered with
    `webkit_web_context_register_uri_scheme()`) work the same way: WebKit
    reports their hosts in lowercase too. Give internationalized host names in
    their ASCII (`xn--`) form. IP addresses are compared in the form the URL
    Standard serializes them, so `http://127.1` matches `http://127.0.0.1` and
    `http://[0:0:0:0:0:0:0:1]` matches `http://[::1]`
  - Opaque origins (a page loaded with `webkit_web_view_load_html()` without
    a base URI, `about:blank`, `data:`, `file:`, sandboxed documents) match no
    entry. They are reported as `null`
  - `slim_bridge_bridge_allow_any_origin()` opts a module out of the check:
    any origin, opaque ones included, may call it. Use it only for modules
    that are safe to expose to any web content, never for modules that handle
    credentials or tokens

A refused request is answered with -32000 (`Origin not allowed: <origin>`)
and reported (`SLIM_BRIDGE_DIAGNOSTIC_ORIGIN_NOT_ALLOWED`). The handler never
runs. The check comes before the method lookup, so a refused page gets -32000
for methods that do not exist too, and cannot learn which ones do.

The handshake (`slimbridge.hello`) is not subject to allowlists: a page of
any origin connects, and then gets -32000 for each module that does not allow
it. A request before the handshake completes gets -32004, whatever its
origin.

### Delivery to the page

Delivery is closed by default too (spec section 12.1): `emit` and `call`
deliver to the page only while the origin of its document is on the
**delivery allowlist** (`slim_bridge_bridge_set_delivery_allowed_origins()`,
with the same entry rules, or `_allow_delivery_to_any_origin()`). A web view
can navigate to any origin, and a page it lands on can listen and handle like
any other page, so without this the app's events and calls would reach a page
the app does not control:

- A refused call fails with -32004 (`Not connected`): the request is never
  sent to the page
- A refused event is dropped
- Both are reported (`SLIM_BRIDGE_DIAGNOSTIC_DELIVERY_ORIGIN_NOT_ALLOWED`)

The page's origin is the one its relay announced with its token. The check
applies where a message is sent: a queued message is checked when the queue is sent, so an allowlist set later still
covers it, and a change to the allowlist applies to the next message. The
handshake (`slimbridge.ready` and the hello result) and the answers to the
page's own requests are not subject to it. Every delivery is bound to the
document's token (see [Transport](#transport)), so a message checked against
one page can never reach its successor.

## Language

The adapter is written in C, as a GObject library with GObject Introspection
data:

- C is the language of GTK and WebKitGTK. A GObject library with a GIR is
  usable from C and C++ directly, and through introspection from Rust (gir
  bindings), Python (PyGObject), JavaScript (GJS), and Vala
- Distributions package C libraries with their usual tooling (pkg-config,
  shared libraries, typelibs)

C is not memory-safe, and the adapter parses messages that web content
sends. Like every adapter, it has its own strict JSON parser: the spec
requires receivers to detect duplicate member names while parsing (spec
section 2), which JavaScriptCore's `JSON.parse` does not do, so it cannot be
used. The risk is reduced by:

- Running the adapter's tests under AddressSanitizer and
  UndefinedBehaviorSanitizer in CI (#49)
- Fuzzing the JSON parser
  ([#226](https://github.com/ProjectFlora/SlimBridge/issues/226))
- Analyzing the C code with CodeQL
  ([#227](https://github.com/ProjectFlora/SlimBridge/issues/227))

Rejected:

- **Rust**: memory-safe, but the WebKitGTK bindings (`webkit6`,
  `webkit2gtk`) are third-party crates, and apps in other languages would
  need a separate C ABI or GObject wrapper around it
- **Vala**: compiles to C and generates the GIR and VAPI, so it reaches the
  same languages as C, but its community is small and shrinking, and it adds
  `valac` as a build dependency

## WebKitGTK APIs

The adapter supports both WebKitGTK APIs, built from one C source:

| API | Toolkit |
| --- | --- |
| `webkitgtk-6.0` | GTK 4 |
| `webkit2gtk-4.1` | GTK 3 (libsoup 3) |

One process cannot load both GTK 3 and GTK 4, so supporting only one API
would exclude either every GTK 3 app or every GTK 4 app. The adapter uses
only `WebKitWebView`, `WebKitUserContentManager`, `WebKitUserScript`, and the
script message API of an isolated script world, where the two APIs differ
little. The differences
stay in one internal compatibility header, and a Meson option picks the API
at build time. Each API builds its own library, and the two install side by
side (see [Installed names](#installed-names)).

`webkit2gtk-4.0` (GTK 3 with libsoup 2) is not supported. It is older than
the minimum below.

## Minimums

The adapter requires **WebKitGTK 2.52** or later, with either API.

- The APIs the adapter needs, a script message handler and user scripts in an
  isolated script world, and calling a JavaScript function with arguments
  instead of a source string (`webkit_web_view_call_async_javascript_function`),
  exist from 2.40. The API floor does not decide the minimum
- WebKitGTK fixes security issues only in its latest stable series (2.54 when
  this was decided). Distributions deliver new upstream series as security
  updates instead of backporting fixes: RHEL 8 and 9 shipped 2.52.4, Debian
  13 shipped 2.54.3, and Ubuntu delivers new upstream releases in its
  security notices. Debian 12's webkit2gtk no longer receives security
  support
- 2.52 is therefore the oldest series that supported distributions still
  ship. The bridge exposes native functionality to web content, so, as on the
  other platforms ([#12](https://github.com/ProjectFlora/SlimBridge/issues/12),
  [#34](https://github.com/ProjectFlora/SlimBridge/issues/34),
  [#41](https://github.com/ProjectFlora/SlimBridge/issues/41)), it does not
  support a WebView that no longer gets security fixes
- Rejected: 2.40, the API floor. It would accept WebKitGTK releases that no
  longer get security fixes, such as Debian 12's

The minimum is enforced twice, because an app can run against an older
WebKitGTK than the one it was built with:

- **At build time**: the Meson dependency requires `>= 2.52` of the selected
  API
- **At run time**: attaching checks `webkit_get_major_version()` and
  `webkit_get_minor_version()` and fails closed with a `GError` below 2.52. A
  `slim_bridge_is_supported()` function lets the app check first and pick a
  fallback, the same shape as Android's `Bridge.isSupported()` and Windows's
  `IsSupported`

These are minimums, not a security patch level. Keep WebKitGTK updated to
the latest release your distribution ships.

The minimum follows the distributions' security support, so it is rechecked
before each major or minor release and when upstream or the distributions move to a newer series.

## Build and layout

The adapter builds with [Meson](https://mesonbuild.com/), the GNOME standard.
Meson's `gnome` module builds the GIR (`gnome.generate_gir`) and embeds the
shim as a GResource (`gnome.compile_resources`), and Meson writes the
pkg-config file, all with tools that ship with GLib and GObject
Introspection. The code is C11, and depends only on GLib (GObject and GIO)
and the selected WebKitGTK API with its JavaScriptCore.

```
linux/
├── README.md
├── meson.build
├── api/                       # the public API listing (docs/public-api.md)
├── meson_options.txt          # webkit_api: '6.0' (default) or '4.1'
├── .clang-format              # the C formatter configuration (#237)
├── ci/build-and-test.sh       # the CI build and test run
├── ci/run-conformance.sh      # the conformance suite run (ci-conformance)
├── ci/fuzz.sh                 # the fuzz build and bounded run (#226)
├── ci/check-format.sh         # the formatter check (#237)
├── fuzz/                      # the libFuzzer targets (#226)
├── include/slimbridge/        # the public header
├── src/                       # the C sources and the internal 4.1/6.0 compatibility header
│   └── resources/             # the shim copy, the relay, and the facade, embedded as a GResource
└── tests/                     # unit tests, the WebView integration test, and the conformance harness
```

The protocol core (`src/sb-core.c`, with the parser in `src/sb-json.c`)
does not depend on WebKit; it follows the Windows core, so the adapters
behave alike. `src/slimbridge-bridge.c` connects it to WebKitGTK.

### Building and testing

```sh
cd linux
meson setup build -Dwebkit_api=6.0     # or -Dwebkit_api=4.1
meson compile -C build
meson test -C build                    # the WebView test needs a display: xvfb-run -a meson test -C build
```

The options are `webkit_api`, `introspection` (`auto`), `tests`
(`true`), and `examples` (`true`). The `examples` option builds the example
app under [`examples/linux/`](../examples/linux/) as `slimbridge-example`,
linking the library of this build; CI builds it for both APIs and does not run
it. The tests are the JSON parser and the core (including the spec's
example messages, read from `spec/examples/`), and a WebView test that loads a
page in a real `WebKitWebView`. CI builds both APIs and runs the tests under
AddressSanitizer and UndefinedBehaviorSanitizer, in a Debian 13 container
([`ci/build-and-test.sh`](ci/build-and-test.sh)). The same run is the coverage
run: CI sets `SLIMBRIDGE_COVERAGE=1`, which adds `-Db_coverage=true` and
exports one LCOV report per API with gcovr (see
[`docs/coverage.md`](../docs/coverage.md#what-the-linux-measurement-covers)).
The WebView test disables
the web process sandbox, which needs user namespaces that CI containers do not
provide; apps keep it.

### Formatting

The C code follows the GTK coding style (the "Code style" section of
[CONTRIBUTING.md](../CONTRIBUTING.md)); the configuration is in
[`.clang-format`](.clang-format), with GLib's own configuration as the
starting point. The formatter is clang-format, pinned to **19.1.7**, because
its output differs between versions: the `Format` job of `CI - linux` runs
[`ci/check-format.sh`](ci/check-format.sh), which checks every C file under
`linux/` with exactly that version and fails when a file does not match the
formatter output.

The check script installs the pinned version itself, so the CI command works
anywhere with Docker, from the repository root:

```sh
docker run --rm -v "$PWD:/src" -w /src debian:trixie bash linux/ci/check-format.sh
```

To format the files after editing them, use the pinned version too (on a
system where Python is managed, `pip install` needs `--break-system-packages`
or a virtualenv):

```sh
python3 -m pip install clang-format==19.1.7
clang-format -i $(git ls-files 'linux/*.c' 'linux/*.h')
```

### Fuzzing

The JSON parser and the inbound message path are fuzzed with
[libFuzzer](https://llvm.org/docs/LibFuzzer.html) under AddressSanitizer and
UndefinedBehaviorSanitizer
([#226](https://github.com/ProjectFlora/SlimBridge/issues/226)):
`fuzz/fuzz-json.c` parses each input at the protocol's nesting limit and at
the materialization levels the core uses, and `fuzz/fuzz-receive.c` hands each
input to a fresh core, covering the size limit, the depth limit, and the
validation of each message kind. The seed corpus is generated at run time from
`spec/examples/` and the conformance cases' `send` steps, plus one message
over the size limit, so it cannot drift from its sources.

The targets are built with clang directly
(`-fsanitize=fuzzer,address,undefined`), not with Meson, so the library build
is untouched. [`ci/fuzz.sh`](ci/fuzz.sh) builds them, generates the corpus,
and runs each target for `SLIMBRIDGE_FUZZ_SECONDS` seconds (default 120); a
crash or a sanitizer report fails the run. The `fuzz` job of the
`CI - linux` workflow runs it and uploads the artifacts when it fails. The
script installs its build dependencies only when they are missing, so it also
runs on a prepared machine (from the repository root):

```sh
SLIMBRIDGE_FUZZ_SECONDS=30 bash linux/ci/fuzz.sh
```

CI runs it in the same Debian 13 container as the test run:

```sh
docker run --rm -v "$PWD:/src" -w /src debian:trixie bash linux/ci/fuzz.sh
```

### Conformance suite

The shared conformance suite
([`conformance/README.md`](../conformance/README.md)) runs in a real
`WebKitWebView` against the adapter, in the `ci-conformance` workflow's
`linux` job ([#51](https://github.com/ProjectFlora/SlimBridge/issues/51)).
The harness ([`tests/test-conformance.c`](tests/test-conformance.c), with the
native test API in [`tests/conformance-native.c`](tests/conformance-native.c))
is the Android harness's shape: WebKitGTK only gives a page the channel and
its scripts when it loads after the attach, so an `afterLoad` case attaches
the bridge before the load with its `slimbridge.ready` held back
(`sb_bridge_hold_ready_for_conformance()`, released by
`sb_bridge_send_ready_for_conformance()` once the case transport has
found the channel; both are internal, so the harness links the library's code
statically), and a `never` case injects the shim and attaches nothing.
The runner page is served through a `slimbridge-test://conformance` scheme
handler over the repository's own `conformance/runner/`.

To run it locally, on any system with WebKitGTK 2.52+, Meson, and Xvfb (the
CI uses the Debian 13 container, `linux/ci/run-conformance.sh`):

```sh
cd linux
meson setup build -Dwebkit_api=6.0 -Dintrospection=disabled
meson compile -C build
SLIMBRIDGE_CONFORMANCE_REPO=.. \
SLIMBRIDGE_CONFORMANCE_REPORT=../conformance-report-linux.json \
  WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS=1 NO_AT_BRIDGE=1 \
  xvfb-run -a ./build/tests/test-conformance
```

It is built for both WebKitGTK APIs like every test, but it is not a
`meson test`: like the other platforms' conformance runs, it is too long for
the regular test run, and the `ci-conformance` workflow runs it. The runner
offers neither capability (the adapter has no native event listener yet, and
the version list is fixed), so the cases that need one report `skipped` in
the report, as on the other platforms without them.

### Installed names

C identifiers use the `SlimBridge` namespace: types `SlimBridge*`, functions
`slim_bridge_*`, macros `SLIM_BRIDGE_*`. The public header is
`<slimbridge/slimbridge.h>`. The shared library exports the `slim_bridge_*`
functions of that header and nothing else (`src/slimbridge.map`), and
`ci/build-and-test.sh` checks them against the committed listing,
`api/slimbridge.api.txt` ([docs/public-api.md](../docs/public-api.md)).

Each API installs under its own names, so both can be installed at once:

| | `webkitgtk-6.0` (GTK 4) | `webkit2gtk-4.1` (GTK 3) |
| --- | --- | --- |
| Library | `libslimbridge-webkitgtk-6.0.so` | `libslimbridge-webkit2gtk-4.1.so` |
| pkg-config | `slimbridge-webkitgtk-6.0` | `slimbridge-webkit2gtk-4.1` |
| Headers | `include/slimbridge-webkitgtk-6.0/slimbridge/` | `include/slimbridge-webkit2gtk-4.1/slimbridge/` |
| GIR and typelib | `SlimBridge-6.0` | `SlimBridge-4.1` |

The GIR namespace version follows the WebKit API, as `WebKit-6.0` and
`WebKit2-4.1` do, so `gi.require_version('SlimBridge', '6.0')` pairs with
`gi.require_version('WebKit', '6.0')`. It names an API line, not a release:
the package version follows the repository's lockstep version.

## JS shim

[`src/resources/slimbridge.js`](src/resources/slimbridge.js)
is the injectable JS shim, generated from [`js/`](../js/) — do not edit
it by hand. After changing `js/`, run `npm run build:shim` (or
`npm run build`) in `js/` and commit the updated copies; CI fails when a copy
is stale. See [Injectable shim](../js/README.md#injectable-shim).
The adapter embeds it in the library as a GResource, so an app needs no
installed data file. Its entry in `SHIM_COPIES` is in
[`js/scripts/shim-build.ts`](../js/scripts/shim-build.ts).
