# Android example app

A small Android app that shows the [Android adapter](../../android/) at work:

- **Setup**: create a `Bridge`, register methods, set the allowlists, and
  attach it to the web view
- **Calls, both ways**: the page calls `demo.add` in Kotlin; the app calls
  `page.getState`, a method the page registered
- **Events**: the app sends `demo.tick` events to the page

The app builds the adapter from this repository through a Gradle composite
build (the `includeBuild("../../android")` in
[`settings.gradle.kts`](settings.gradle.kts)), so it always builds against
the current sources.

## Run it

Requirements: JDK 17, an Android SDK with platform 37 (the build finds it
through `ANDROID_HOME` or `local.properties`), and a device or emulator whose
Android System WebView passes the adapter's feature check (Chromium 101 or
later; see [android/README.md](../../android/README.md#required-webview-features)).

With Android Studio, open `examples/android/` and run the `app` configuration.

From the command line:

```sh
cd examples/android
./gradlew :app:installDebug    # build and install on the connected device
```

CI assembles the APK (`./gradlew :app:assembleDebug`) but does not run the
app.

## What to try

The app shows the page and two buttons above a log.

1. The page's header reads `bridge: connected` once the handshake is done.
2. On the page, tap **Call demo.add**: the app adds the numbers and the page
   shows `2 + 3 = 5`. **Call demo.status** returns the device model.
3. In the app, tap **Emit demo.tick**: the page lists each event it receives.
4. In the app, tap **Call page.getState**: the page answers with its state,
   and the app's log shows the result.
5. The page's origin is `https://appassets.androidplatform.net`, and only the
   `demo` module allows it: a method in another module would be refused with
   -32000 (see [Origins and frames](../../android/README.md#origins-and-frames)).

## How it works

| File | Role |
|---|---|
| [`app/src/main/kotlin/.../ExampleActivity.kt`](app/src/main/kotlin/net/projectflora/slimbridge/example/ExampleActivity.kt) | The one activity: sets up the bridge and the web view, and runs the app's side of the demo |
| [`app/src/main/assets/web/index.html`](app/src/main/assets/web/index.html) | The demo page |
| [`settings.gradle.kts`](settings.gradle.kts) | The Gradle build, including the adapter from `../../android` |

### Setup (`ExampleActivity.onCreate`)

```kotlin
bridge = Bridge(Bridge.Options.Builder().setOnDiagnostic { diagnostic -> /* log it */ }.build())
bridge.register("demo.add") { params -> /* a + b */ }
bridge.setAllowedOrigins("demo", AllowedOrigins.Origins(setOf(PAGE_ORIGIN)))

bridge.attach(webView, setOf(PAGE_ORIGIN))   // before loading the page
webView.loadUrl("$PAGE_ORIGIN/assets/web/index.html")
```

- The activity keeps the bridge in a field and detaches it in `onDestroy`.
- The bridge injects the JS shim into the page (`injectsShim` is on by
  default), so the page needs no build step or npm install: it uses
  `SlimBridge.bridge`, which the shim defines before the page's scripts run.
- `Bridge.isSupported()` is checked before attaching: when the installed
  WebView is too old, the app shows a message instead (the bridge fails
  closed; see
  [When a feature is missing](../../android/README.md#when-a-feature-is-missing)).

### Why `WebViewAssetLoader`

The allowlists match the **origin** of the page's main frame. A page loaded
from `file://` has an opaque origin, which matches no allowlist entry.
`WebViewAssetLoader` (from `androidx.webkit`) serves the bundled `web/`
folder at `https://appassets.androidplatform.net`, so the page's origin is a
real origin the allowlists name, and the app needs no network: the
page never leaves the device, so the manifest declares no `INTERNET`
permission. A page on a web server works the same way, with its `https://`
origin. See [Origins and frames](../../android/README.md#origins-and-frames).

### The page (`web/index.html`)

```js
const sum = await bridge.call('demo.add', { a, b });     // page → app
bridge.on('demo.tick', (data) => { /* show it */ });     // app → page events
bridge.handle('page.getState', () => ({ ticksReceived })); // app → page calls
```

Errors from the app arrive as `SlimBridge.BridgeError`, with the protocol's
`code` and `message`.

### The app's side

```kotlin
bridge.setDeliveryAllowedOrigins(AllowedOrigins.Origins(setOf(PAGE_ORIGIN)))
```

Events and calls reach the page only while its origin is on the delivery
allowlist, which is closed by default.

```kotlin
bridge.emit("demo.tick", JsonObject("count" to JsonNumber.of(tickCount)))
```

`emit` is fire and forget. `Bridge.call` is `suspend` and main-thread-only,
and the app has no coroutine dependency, so the call starts as a coroutine on
the main thread with `startCoroutine`, and `resumeWith` delivers the result
to the log:

```kotlin
suspend { bridge.call("page.getState", timeout = Duration.ofSeconds(5)) }
    .startCoroutine(object : Continuation<JsonValue> { /* log the result */ })
```

Both work as soon as the page is loading: messages made before the page's
handshake completes wait in a queue and go out once it connects (spec
§13.6).

## Not shown

- Events from the page to the app: the adapter has no native-side listener
  API yet, so events the page sends are dropped (see
  [Status](../../android/README.md#status)).
- The origin allowlist as something to toggle: the `apple/` example shows a
  module the page may not call until you allow it. Here the allowlists are
  set once, for the `demo` module and for delivery.
- Bundling the `slimbridge` npm package in the page instead of using the
  injected shim (`injectsShim: false`; see the
  [JS package](../../js/README.md)).
