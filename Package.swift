// swift-tools-version: 6.0
import PackageDescription
// The `.macro` target kind (used below for the macro target of issue #54) is
// declared in this module, not in PackageDescription.
import CompilerPluginSupport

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
//
// The `SlimBridgeMacros` target holds the declaration macros of issue #54.
// A macro is a compiler plugin: swift-syntax below is a build-time dependency
// only and is never linked into the `SlimBridge` product.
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
        .library(
            name: "SlimBridgeMacros",
            targets: ["SlimBridgeMacros"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax.git", from: "600.0.0"),
    ],
    targets: [
        .target(
            name: "SlimBridge",
            path: "apple/Sources/SlimBridge",
            // The injectable JS shim, generated from js/ (npm run build:shim).
            resources: [.copy("Resources/slimbridge.js")]
        ),
        .macro(
            name: "SlimBridgeMacros",
            dependencies: [
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
            ],
            path: "apple/Sources/SlimBridgeMacros"
        ),
        .testTarget(
            name: "SlimBridgeTests",
            dependencies: [
                "SlimBridge",
                "SlimBridgeMacros",
                .product(name: "SwiftSyntaxMacrosTestSupport", package: "swift-syntax"),
            ],
            path: "apple/Tests/SlimBridgeTests"
        ),
    ]
)
