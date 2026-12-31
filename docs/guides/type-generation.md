# Type generation

The bridge's messages are JSON, so a page can call any method by name. For
typed calls, describe each native module once as a **method definition file**,
and generate a typed TypeScript wrapper from it. The same declaration can also
drive the native registration on Apple and Android.

The pipeline has three parts:

1. **The method definition format** ([spec/method-definitions.md](../../spec/method-definitions.md)):
   one JSON file per native module — its methods, params, results, events, and
   error codes.
2. **The native emitters** (Apple's macros, Android's annotation processor):
   declare the module in code and emit its definition file at build time.
3. **The TypeScript generator** (`slimbridge-generate`): read the definitions
   directory and write one typed wrapper per module for the page.

## Declare the module natively (optional)

### Apple: macros

The `SlimBridgeMacros` product provides `@SlimBridgeModule`, `@SlimBridgeMethod`,
and `@SlimBridgeEvent`. They generate the typed registration, the typed event
helpers, and the module's method definition file:

```swift
import SlimBridge
import SlimBridgeMacros

@SlimBridgeModule("sensor")
struct Sensor: SlimBridgeModule {
    struct Reading: Codable, Sendable { var value: Double }
    struct Tick: Codable, Sendable { var count: Int }

    @SlimBridgeMethod
    static func reading(_ params: Reading) async throws -> String { "ok" }

    @SlimBridgeEvent
    static func tick(_ data: Tick) {}   // never called; an emit helper is generated
}

try Sensor.register(on: bridge)
try Sensor.emitTick(on: bridge, Sensor.Tick(count: 1))
// Emit the definition file for the generator (a build step or a test):
try Sensor.writeMethodDefinitions(to: URL(filePath: "slimbridge")) // slimbridge/sensor.json
```

The macros are a compiler plugin built on swift-syntax: a build-time dependency
only, never linked into the app. See
[Declaring modules with macros](../../apple/README.md#declaring-modules-with-macros).

### Android: annotations and KSP

The `slimbridge` library carries the `@SlimBridgeModule`, `@SlimBridgeMethod`,
and `@SlimBridgeEvent` annotations; the `slimbridge-processor` (a KSP build-time
tool) generates the registration object, the emit helpers, and the module's
`{module}.json`:

```kotlin
@SlimBridgeModule("sensor")
object SensorModule {
    data class Reading(val value: Double)

    @SlimBridgeMethod
    fun reading(params: Reading): String = ...      // registered as sensor.reading

    @SlimBridgeEvent("calibrationFailed")
    fun calibrationFailed() {}                      // an emit helper is generated
}
```

```kotlin
// app/build.gradle.kts
plugins {
    id("com.android.application")
    id("com.google.devtools.ksp")
}
dependencies {
    implementation("net.project-flora:slimbridge:1.0.0")
    ksp("net.project-flora:slimbridge-processor:1.0.0")
}
```

Call `SensorModuleSlimbridge.register(bridge)` where the hand-registered module
would be registered. The processor emits `{module}.json` into the KSP generated
resources; copy the emitted files into a definitions directory under source
control. See [Declaring modules with annotations](../../android/README.md#declaring-modules-with-annotations).

## Generate the typed wrappers

The `slimbridge-generate` command reads a definitions directory and writes one
typed TypeScript wrapper per module — the named types from the file's `$defs`, a
facade interface with one typed method per native method and one typed listener
per event, and a factory that wraps a bridge with them:

```sh
npx slimbridge-generate --definitions <dir> --out <dir> [--check] [--import-source <spec>]
```

Run it in a project that has `slimbridge` installed. A generated wrapper for a
`demo` module with an `add` method and a `tick` event is used like this:

```ts
import { createDemo } from './generated/demo.js';

const demo = createDemo(bridge);
const sum: number = await demo.add({ a: 1, b: 2 }); // typed params and result
demo.onTick((data) => console.log(data.count));     // typed event data
demo.onActive(() => {});                            // an event without a payload takes no argument
```

Output is deterministic: every list is sorted, so regenerating produces the same
text for the same definitions. An event without `data` gets a listener that takes
no argument, and an event whose `data` is the null type gets `(data: null) => void`
— the two are never collapsed (spec §5).

## Keep the wrappers fresh in CI

`--check` writes nothing and fails if a checked-in wrapper is stale, or a file in
the output directory no longer has a definition file behind it. Regenerate and
diff in CI; in this repository that is `npm run check:generate`.

## Placement

By the convention of [spec §10](../../spec/method-definitions.md#10-placement-in-an-apps-build),
the emitted `{module}.json` files live in a definitions directory under source
control — `slimbridge/` at the repository root, by convention — which is the
generator's input. The files are build-time artifacts: they are never bundled
into web content or sent over the bridge.

## See also

- [spec/method-definitions.md](../../spec/method-definitions.md) — the definition format
- [Generating types from method definitions](../../js/README.md#generating-types-from-method-definitions) — the generator's full behavior
- [Events](events.md) and [Native-to-JS calls](native-to-js-calls.md) — what the typed wrappers call