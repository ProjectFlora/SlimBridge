# linux

The Linux adapter, built on [WebKitGTK](https://webkitgtk.org/), in C.

The language, the WebKitGTK APIs, the minimum, and the project layout below
were decided in [#48](https://github.com/ProjectFlora/SlimBridge/issues/48).
The adapter itself lands in
[#49](https://github.com/ProjectFlora/SlimBridge/issues/49) and later issues
of the Linux milestone.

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
script message reply API, where the two APIs differ little. The differences
stay in one internal compatibility header, and a Meson option picks the API
at build time. Each API builds its own library, and the two install side by
side (see [Installed names](#installed-names)).

`webkit2gtk-4.0` (GTK 3 with libsoup 2) is not supported. It is older than
the minimum below.

## Minimums

The adapter requires **WebKitGTK 2.52** or later, with either API.

- The APIs the adapter needs, a script message handler that can reply
  (`webkit_user_content_manager_register_script_message_handler_with_reply`)
  and calling a JavaScript function with arguments instead of a source string
  (`webkit_web_view_call_async_javascript_function`), exist from 2.40. The API
  floor does not decide the minimum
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
  `IsSupported`. Both are implemented in #49

These are minimums, not a security patch level. Keep WebKitGTK updated to
the latest release your distribution ships.

The minimum follows the distributions' security support, so it is rechecked
before 1.0 and when upstream or the distributions move to a newer series.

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
├── meson_options.txt          # webkit_api: '6.0' (default) or '4.1'
├── include/slimbridge/        # public headers
├── src/                       # C sources and the internal 4.1/6.0 compatibility header
│   └── resources/slimbridge.js   # the shim copy, embedded as a GResource
└── tests/
```

The build files, headers, and sources are added with the code in #49. Until
then, only this README and the shim copy are here.

### Installed names

C identifiers use the `SlimBridge` namespace: types `SlimBridge*`, functions
`slim_bridge_*`, macros `SLIM_BRIDGE_*`. The public header is
`<slimbridge/slimbridge.h>`.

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
