// swift-tools-version: 6.0
import PackageDescription

// The SwiftPM manifest for the Apple platform adapter (WKWebView-based,
// for iOS, iPadOS, and macOS). SwiftPM only reads the manifest at the
// repository root, so it lives here while the sources live under `apple/`.
//
// There is no `platforms` entry yet: the minimum supported Apple OS
// versions are still open (issue #12, area:apple). Once decided, add e.g.
// `platforms: [.iOS(.v16), .macOS(.v13)]`.
//
// The target is a placeholder (one source file) so the package resolves;
// the WKWebView-based bridge core replaces it in a later milestone
// (issue #13, area:apple).
let package = Package(
    name: "SlimBridge",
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
