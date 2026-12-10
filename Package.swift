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
// The `SlimBridge` target is the WKWebView adapter (issue #13); its tests
// live under `apple/Tests/` and include a WKWebView-backed integration test
// that runs on macOS.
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
        .testTarget(
            name: "SlimBridgeTests",
            dependencies: ["SlimBridge"],
            path: "apple/Tests/SlimBridgeTests",
            resources: [
                .copy("conformance.html"),
                .copy("../../conformance/cases.js"),
                .copy("../../conformance/runner.js"),
            ]
        ),
    ]
)
