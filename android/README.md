# android

The Android adapter, built on the platform WebView (Gradle build).

Placeholder — the adapter, its build, and its language choice land in a later
milestone.

## Shim artifact

The injectable JS shim for WebView content is copied from `js/build/shim.js`.
To copy it to your resources directory:

```sh
node scripts/copy-shim.js android .
```

This will place the shim at `app/src/main/assets/slimbridge/shim.js`.

Keep this shim up to date by running the same command after each update to
`js/build/shim.js`. Use the CI diff check to verify your copies are current.
