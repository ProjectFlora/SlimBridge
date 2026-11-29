# apple

The Swift adapter for iOS, iPadOS, and macOS, built on WKWebView.

The root [`Package.swift`](../Package.swift) manifest declares the
`SlimBridge` target with its sources under `apple/` — SwiftPM only reads the
manifest at the repository root, so the manifest lives at the root while the
sources live here. The minimum supported OS versions are still open (issue
#12, `area:apple`).

The current source tree is a placeholder so the SwiftPM target is non-empty;
the WKWebView-based bridge core replaces it in a later milestone (issue #13,
`area:apple`).

## Shim artifact

The injectable JS shim for WebView content is copied from `js/build/shim.js`.
To copy it to your resources directory:

```sh
node scripts/copy-shim.js apple .
```

This will place the shim at `Resources/Bundle.framework/Frameworks/SlimBridge/Resources/shim.js`.

Keep this shim up to date by running the same command after each update to
`js/build/shim.js`. Use the CI diff check to verify your copies are current.
