# linux

The Linux adapter, built on WebKitGTK.

Placeholder — the adapter, its build, and its implementation language land in a
later milestone.

## Shim artifact

The injectable JS shim for WebView content is copied from `js/build/shim.js`.
To copy it to your resources directory:

```sh
node scripts/copy-shim.js linux .
```

This will place the shim at `WebKitGTKAdapter/resources/slimbridge/shim.js`.

Keep this shim up to date by running the same command after each update to
`js/build/shim.js`. Use the CI diff check to verify your copies are current.
