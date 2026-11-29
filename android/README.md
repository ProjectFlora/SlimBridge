# android

The Android adapter, built on the platform WebView (Gradle build).

Placeholder — the adapter, its build, and its language choice land in a later
milestone.

## JS shim

[`shim/slimbridge.js`](shim/slimbridge.js)
is the injectable JS shim, generated from [`js/`](../js/) — do not edit
it by hand. After changing `js/`, run `npm run build:shim` (or
`npm run build`) in `js/` and commit the updated copies; CI fails when a copy
is stale. See [Injectable shim](../js/README.md#injectable-shim).
The adapter will load it from here; when the adapter's build layout needs
another place, move the entry in `SHIM_COPIES` in
[`js/scripts/shim-build.ts`](../js/scripts/shim-build.ts).
