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
// The `SlimBridgeMacros` product is the interface of the declaration macros
// of issue #54: it declares the `@SlimBridgeModule`, `@SlimBridgeMethod`, and
// `@SlimBridgeEvent` attributes and wires them to the `SlimBridgeMacroImplementation`
// macro target, which is a compiler plugin: swift-syntax below is a
// build-time dependency only and is never linked into the `SlimBridge`
// product. An app that declares no module with macros never builds it.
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
        // A range of majors, not a single major: swift-syntax raises its major
        // with each Swift release, and an app that uses SlimBridgeMacros with
        // another package on a newer major can then resolve both. The range
        // covers the majors the macro code builds and passes the macro tests
        // with; ci-swift-syntax.yml runs those tests at both endpoints.
        .package(url: "https://github.com/swiftlang/swift-syntax.git", "600.0.0"..<"602.0.0"),
    ],
    targets: [
        .target(
            name: "SlimBridge",
            path: "apple/Sources/SlimBridge",
            // The injectable JS shim, generated from js/ (npm run build:shim).
            resources: [.copy("Resources/slimbridge.js")],
            swiftSettings: [.unsafeFlags(["-O"])]
        ),
        // The macro declarations an app imports (`import SlimBridgeMacros`).
        // The dependency on the implementation target is what loads the
        // plugin into the compilations of the apps that use the attributes.
        .target(
            name: "SlimBridgeMacros",
            dependencies: ["SlimBridgeMacroImplementation"],
            path: "apple/Sources/SlimBridgeMacros"
        ),
        .macro(
            name: "SlimBridgeMacroImplementation",
            dependencies: [
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
            ],
            path: "apple/Sources/SlimBridgeMacroImplementation"
        ),
        .testTarget(
            name: "SlimBridgeTests",
            dependencies: [
                "SlimBridge",
                "SlimBridgeMacros",
                "SlimBridgeMacroImplementation",
                .product(name: "SwiftSyntaxMacrosTestSupport", package: "swift-syntax"),
            ],
            path: "apple/Tests/SlimBridgeTests"
        ),
    ]
)
