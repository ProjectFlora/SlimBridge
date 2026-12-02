// swift-tools-version: 6.0
import PackageDescription

// The SwiftPM manifest for the Apple platform adapter (WKWebView-based,
// for iOS, iPadOS, and macOS). SwiftPM only reads the manifest at the
// repository root, so it lives here while the sources live under `apple/`.
//
// Minimum supported OS versions: iOS/iPadOS 18 and macOS 15 (iPadOS follows
// `.iOS`). See "Supported platforms" in README.md for the rationale
// (issue #12).
//
// The target is a placeholder (one source file) so the package resolves;
// the WKWebView-based bridge core replaces it in a later milestone
// (issue #13, area:apple).
let package = Package(
    name: "SlimBridge",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "SlimBridge",
            targets: ["SlimBridge"]
        ),
    ],
    targets: [
        .target(
            name: "SlimBridge",
            path: "apple/Sources/SlimBridge",
            // The injectable JS shim, generated from js/ (npm run build:shim).
            resources: [.copy("Resources/slimbridge.js")]
        ),
    ]
)
