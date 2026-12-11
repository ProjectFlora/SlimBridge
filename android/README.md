# android

The Android adapter, built on the platform WebView through
[`androidx.webkit`](https://developer.android.com/jetpack/androidx/releases/webkit)
(Kotlin, Gradle build).

The adapter itself lands in
[#35](https://github.com/ProjectFlora/SlimBridge/issues/35). The minimums and
the project layout below were decided in
[#34](https://github.com/ProjectFlora/SlimBridge/issues/34).

## Minimums

| Requirement | Minimum |
| --- | --- |
| Android | 10 (API level 29, `minSdk = 29`) |
| `androidx.webkit` | 1.18.0 |
| WebView features | `WEB_MESSAGE_LISTENER` and `DOCUMENT_START_SCRIPT` |

### Android 10 (API level 29)

- Chromium 139 set its minimum to Android 10 (API level 29)
  ([chromium-dev announcement](https://groups.google.com/a/chromium.org/g/chromium-dev/c/vEZz0721rUY)),
  and current Android System WebView releases need Android 10 or later. On
  Android 8 and 9 the WebView stopped at Chromium 138 and no longer gets
  security fixes. The bridge exposes native functionality to web content, so
  it does not support Android versions whose WebView no longer gets security
  fixes. This is the same rule as the Apple minimums
  (see [Supported platforms](../README.md#supported-platforms))
- The API floor does not decide the minimum: `androidx.webkit` 1.16 and later
  need only API level 24
- Rejected: API level 24 (the `androidx.webkit` floor) and API level 26. Both
  reach more devices, but include WebViews without security fixes, and widen
  the range of JavaScript engines the [`js/`](../js/) shim must run on

Like the Apple minimums, this is a deployment minimum, not a security patch
level. The WebView updates through Google Play independently of the OS, so a
device on Android 10 or later can still run an outdated WebView. Keep the
Android System WebView up to date.

The minimum follows Chromium's supported Android versions, so it is rechecked
before 1.0 and whenever Chromium drops another Android version.

### `androidx.webkit` 1.18.0

The library depends on `androidx.webkit` 1.18.0, the current stable release
(its own `minSdk` is 24, below the library's). The APIs the adapter needs are
older (`WEB_MESSAGE_LISTENER` was added in 1.3.0, `DOCUMENT_START_SCRIPT` in
1.9.0), but depending on an older release would only widen the range to test.
Gradle resolves the highest version that any dependency requests, so this is a
floor for apps, not a pin.

`androidx.webkit` and the Kotlin standard library are the only runtime
dependencies. Both are part of Android's standard WebView and Kotlin stack, as
the "no third-party runtime dependencies" rule allows.

### Required WebView features

The adapter needs two features of the installed WebView:

- `WEB_MESSAGE_LISTENER` (`WebViewCompat.addWebMessageListener`): carries
  messages from the page, with the sender's origin and a reply proxy for the
  sending frame. The per-module origin allowlist depends on that origin
- `DOCUMENT_START_SCRIPT` (`WebViewCompat.addDocumentStartJavaScript`):
  registers the shim to run before page scripts in frames that match the
  injection origin rules and begin loading after registration. Attach before
  navigating, or reload an already loaded page to make the shim available there

The WebView updates independently of the OS, so the adapter checks the
features at run time, with `WebViewFeature.isFeatureSupported`, instead of
relying on the API level.

The feature check alone may not be enough for the shim: the shim is built for
ES2022 and calls `Object.hasOwn` (Chromium 93) during initialization, while
the factory WebView of Android 10 runs Chromium 74. Before the adapter ships,
[#121](https://github.com/ProjectFlora/SlimBridge/issues/121) finds the oldest
WebView that passes the feature check, and either makes the shim run on it or
adds a WebView version floor to the support check below, so that every WebView
the adapter accepts can run the shim.

### When a feature is missing

The adapter fails closed:

- Attaching the bridge to a WebView that lacks either feature throws a
  dedicated exception. The bridge is never half attached
- A static support check (`isSupported()`) lets the app find this out before
  attaching, and choose its own fallback (for example, a page without native
  features, or a prompt to update the WebView)
- The adapter never falls back to `addJavascriptInterface` or to injecting the
  shim with `evaluateJavascript`. They do not tell the native side which origin
  sent a message, so the origin allowlist could not be enforced

The exact names of the exception and the check are part of the adapter's API
(#35).

## Project layout

```
android/
├── settings.gradle.kts         # the Gradle build root for the adapter
├── build.gradle.kts
├── gradle/
│   ├── libs.versions.toml      # AGP, Kotlin, and dependency versions
│   └── wrapper/
├── gradlew, gradlew.bat
└── slimbridge/                 # the library module (an Android library, AAR)
    ├── build.gradle.kts
    └── src/
        ├── main/
        │   ├── assets/slimbridge/slimbridge.js   # the JS shim (generated)
        │   └── kotlin/
        ├── test/               # unit tests
        └── androidTest/        # instrumented WebView tests
```

- `android/` is a Gradle build root of its own, so the Android build stays out
  of the other platforms' way (the repository root already holds the SwiftPM
  manifest). Build from `android/`: `./gradlew build`
- One library module, `slimbridge`. The Gradle files and the Kotlin code are
  added with the adapter (#35); this directory has only the shim until then
- The Maven coordinates and the Kotlin package are decided with the adapter
  and its publishing
  ([#39](https://github.com/ProjectFlora/SlimBridge/issues/39))

### Toolchain

| Tool | Version |
| --- | --- |
| Android Gradle Plugin (AGP) | 9.5 (9.5.3, the current stable release) |
| Kotlin | AGP 9's built-in Kotlin support, so the compiler is the Kotlin Gradle Plugin version AGP depends on |
| Kotlin language and API version | 2.2 |
| JDK | 17 (Gradle toolchain) |
| `compileSdk` | The highest stable API level that the AGP release supports |

- AGP 9 builds Kotlin itself, so the module does not apply the separate
  `org.jetbrains.kotlin.android` plugin
- The Kotlin language and API version are set to 2.2, the oldest Kotlin Gradle
  Plugin that AGP 9 supports, so that apps on Kotlin 2.2 or later can use the
  library
- `libs.versions.toml` holds every version, so that updates touch one file

## JS shim

[`slimbridge/src/main/assets/slimbridge/slimbridge.js`](slimbridge/src/main/assets/slimbridge/slimbridge.js)
is the injectable JS shim, generated from [`js/`](../js/) — do not edit
it by hand. After changing `js/`, run `npm run build:shim` (or
`npm run build`) in `js/` and commit the updated copies; CI fails when a copy
is stale. See [Injectable shim](../js/README.md#injectable-shim).

The shim is packaged as an asset of the library (AAR), and the adapter reads it
from there for `addDocumentStartJavaScript`. The `slimbridge/` directory inside
`assets/` keeps it from clashing with the app's own assets, which are merged
with the library's when the app is built. The path is the Android entry in
`SHIM_COPIES` in [`js/scripts/shim-build.ts`](../js/scripts/shim-build.ts).
