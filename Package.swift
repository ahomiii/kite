// swift-tools-version:6.0
import PackageDescription

// Kite — a tiny native WebKit browser. Release builds are whole-module optimized,
// dead-stripped and stripped by scripts/build-app.sh.
let vendored: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "Kite",
    // iOS: only BlockerKit and LoginSyncKit build for it; the iOS / iPadOS app is
    // iOS/Kite.xcodeproj (generated from iOS/project.yml) and links those products.
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [
        .executable(name: "Kite", targets: ["Kite"]),
        .library(name: "BlockerKit", targets: ["BlockerKit"]),
        .library(name: "LoginSyncKit", targets: ["LoginSyncKit"]),
    ],
    dependencies: [
        // Auto-updates (same pinned version and pattern as Clamshell).
        // All Sparkle imports live in Sources/Kite/App/UpdaterController.swift behind #if canImport(Sparkle).
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.9.6"),
    ],
    targets: [
        .executableTarget(
            name: "Kite",
            dependencies: [
                "BlockerKit", "LoginSyncKit", "PublicSuffixList", "Punycode", "FullscreenClient", "ChromiumShims", "BGE", "StackCapture",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/Kite",
            swiftSettings: [
                // -Osize: the app's own code is UI glue, menus and feature plumbing; measured
                // 2026-12-01, it makes the binary ~1 MB smaller with launch, input latency and
                // page loads unchanged (docs/performance.md). BlockerKit and its engine stay -O.
                .unsafeFlags(["-enforce-exclusivity=unchecked", "-Osize"], .when(configuration: .release)),
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                // Sparkle.framework is embedded in Contents/Frameworks/ by scripts/build-app.sh.
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
                .unsafeFlags(["-Xlinker", "-dead_strip"], .when(configuration: .release)),
            ]
        ),
        .target(name: "FullscreenClient"),
        .target(name: "ChromiumShims"),
        // The freeze recorder's reading of the main thread's stack. C: nothing in it may allocate.
        .target(name: "StackCapture"),
        // Tab search's language model in plain C. Optimized in debug builds too: at -O0 a query takes
        // hundreds of milliseconds and the self-tests would measure that.
        .target(name: "BGE", cSettings: [.unsafeFlags(["-O2"])]),
        // Built-in ad blocker (the user's ClamBlock lists and engine). It links no GPL code:
        // list conversion runs in the separate kite-filter-tool program (below).
        .target(name: "BlockerKit",
                dependencies: ["PublicSuffixList"],
                path: "Sources/BlockerKit",
                exclude: ["README.md"],
                swiftSettings: [.swiftLanguageMode(.v6)]),
        // Login sync through the user's iCloud (CloudKit, end-to-end encrypted): Mac and iOS.
        .target(name: "LoginSyncKit", path: "Sources/LoginSyncKit", exclude: ["README.md"]),
        .target(name: "Punycode", path: "ThirdParty/PunycodeSwift/Sources",
                exclude: ["Punycode.h"], swiftSettings: vendored),
        .target(name: "PublicSuffixList", path: "ThirdParty/swift-psl/Sources/PublicSuffixList",
                swiftSettings: vendored),
        .target(name: "ContentBlockerConverter", dependencies: ["Punycode", "PublicSuffixList"],
                path: "ThirdParty/SafariConverterLib/Sources/ContentBlockerConverter", swiftSettings: vendored),
        .target(name: "FilterEngine", dependencies: ["ContentBlockerConverter", "PublicSuffixList"],
                path: "ThirdParty/SafariConverterLib/Sources/FilterEngine", swiftSettings: vendored),
        // GPL-3.0-only helper program around AdGuard's SafariConverterLib (the two targets above):
        // converts filter lists and exports the advanced rules as data. Kite.app ships it in
        // Contents/Helpers/ and runs it as a separate process (BlockerKit's FilterTool); nothing
        // of it is linked into Kite. GPL-3.0-only, like the library.
        .executableTarget(name: "kite-filter-tool", dependencies: ["ContentBlockerConverter", "FilterEngine", "PublicSuffixList"],
                          path: "Tools/kite-filter-tool", exclude: ["LICENSE"], swiftSettings: vendored,
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip"], .when(configuration: .release))]),
        .executableTarget(name: "BlockerKitSmoke", dependencies: ["BlockerKit"], path: "Tests/BlockerKitSmoke"),
        // Test only, never shipped: AdGuard's FilterEngine against BlockerKit's own advanced-rule index.
        .executableTarget(name: "BlockerParity", dependencies: ["BlockerKit", "FilterEngine", "ContentBlockerConverter", "PublicSuffixList"],
                          path: "Tests/BlockerParity"),
        .executableTarget(name: "LoginSyncSmoke", dependencies: ["LoginSyncKit"], path: "Tests/LoginSyncSmoke"),
        .executableTarget(name: "PasswordSyncSmoke", dependencies: ["LoginSyncKit"], path: "Tests/PasswordSyncSmoke"),
    ],
    swiftLanguageModes: [.v5]
)
