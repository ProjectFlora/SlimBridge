# windows

The Windows adapter, built on WebView2 (.NET).

Placeholder — the adapter and its build land in a later milestone.

## Shim artifact

The injectable JS shim for WebView content is copied from `js/build/shim.js`.
To copy it to your resources directory:

```sh
node scripts/copy-shim.js windows .
```

This will place the shim at `WebView2Adapter/Resources/slimbridge/shim.js`.

Keep this shim up to date by running the same command after each update to
`js/build/shim.js`. Use the CI diff check to verify your copies are current.
