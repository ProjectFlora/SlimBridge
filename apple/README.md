# apple

The Swift adapter for iOS, iPadOS, and macOS, built on WKWebView.

The root [`Package.swift`](../Package.swift) manifest declares the
`SlimBridge` target with its sources under `apple/` — SwiftPM only reads the
manifest at the repository root, so the manifest lives at the root while the
sources live here. The minimum supported OS versions are iOS/iPadOS 18 and
macOS 15; see [Supported platforms](../README.md#supported-platforms) for the
rationale.

The current source tree is a placeholder so the SwiftPM target is non-empty;
the WKWebView-based bridge core replaces it in a later milestone (issue #13,
`area:apple`).

## JS shim

[`Sources/SlimBridge/Resources/slimbridge.js`](Sources/SlimBridge/Resources/slimbridge.js)
is the injectable JS shim, generated from [`js/`](../js/) — do not edit
it by hand. After changing `js/`, run `npm run build:shim` (or
`npm run build`) in `js/` and commit the updated copies; CI fails when a copy
is stale. See [Injectable shim](../js/README.md#injectable-shim).
It is declared as a resource of the `SlimBridge` target in
[`Package.swift`](../Package.swift), so it ships in `Bundle.module`.
