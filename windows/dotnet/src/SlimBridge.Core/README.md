# SlimBridge.Core

The protocol core of [SlimBridge](https://github.com/ProjectFlora/SlimBridge)
for .NET: the protocol handling, the origin checks, the size limits, and the
injectable JS shim. It has no dependencies and does not depend on WebView2 or
on Windows.

Apps do not install this package directly. Install the adapter for your web
view, which brings this package with it:

- [`SlimBridge.WebView2`](https://www.nuget.org/packages/SlimBridge.WebView2):
  WebView2 in WPF and WinForms apps
- [`SlimBridge.WinUI`](https://www.nuget.org/packages/SlimBridge.WinUI):
  WebView2 in WinUI 3 apps

The public types an app uses with an adapter live here, in the
`ProjectFlora.SlimBridge` namespace: `MethodHandler`, `BridgeException`,
`AllowedOrigins`, `JsonValue`, and `Diagnostic`.

## Requirements

- .NET 10 (`net10.0`)

## Documentation

- [Windows adapter guide](https://github.com/ProjectFlora/SlimBridge/blob/main/windows/README.md)
- [The SlimBridge protocol](https://github.com/ProjectFlora/SlimBridge/blob/main/spec/protocol.md)
- [Changelog](https://github.com/ProjectFlora/SlimBridge/blob/main/CHANGELOG.md)

From 1.0, a breaking change needs a major version.
Licensed under the Apache License 2.0.
