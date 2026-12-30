// BlockerKit — what to add to the root Package.swift (swift-tools-version:6.0).
//
// 1. Add these targets to `targets:` (paths are relative to the package root).
//    The vendored targets keep Swift 5 language mode (upstream code); BlockerKit
//    itself is Swift 6 strict-concurrency clean, so it opts into `.v6` even though
//    the package default is `swiftLanguageModes: [.v5]`.
//    No SwiftPM resources anywhere: swift-psl is patched to read its data from
//    Contents/Resources/Blocker/psl, so there is no `*_*.bundle` to ship.

let blockerVendored: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let blockerTargets: [Target] = [
    .target(name: "Punycode",
            path: "ThirdParty/PunycodeSwift/Sources",
            exclude: ["Punycode.h"],
            swiftSettings: blockerVendored),
    .target(name: "PublicSuffixList",
            path: "ThirdParty/swift-psl/Sources/PublicSuffixList",
            swiftSettings: blockerVendored),
    .target(name: "ContentBlockerConverter",
            dependencies: ["Punycode", "PublicSuffixList"],
            path: "ThirdParty/SafariConverterLib/Sources/ContentBlockerConverter",
            swiftSettings: blockerVendored),
    .target(name: "FilterEngine",
            dependencies: ["ContentBlockerConverter", "PublicSuffixList"],
            path: "ThirdParty/SafariConverterLib/Sources/FilterEngine",
            swiftSettings: blockerVendored),
    .target(name: "BlockerKit",
            dependencies: ["PublicSuffixList"],
            path: "Sources/BlockerKit",
            exclude: ["README.md"],
            swiftSettings: [.swiftLanguageMode(.v6)]),
    // The GPL converter BlockerKit runs as a separate program (never linked into the app);
    // ship it in Contents/Helpers (scripts/build-app.sh).
    .executableTarget(name: "kite-filter-tool",
                      dependencies: ["ContentBlockerConverter", "FilterEngine", "PublicSuffixList"],
                      path: "Tools/kite-filter-tool", exclude: ["LICENSE"],
                      swiftSettings: blockerVendored),
    // Optional: the WebKit smoke test (scripts/blocker-smoke.sh builds it on its own,
    // so you only need this if you want `swift run BlockerKitSmoke` from the root).
    .executableTarget(name: "BlockerKitSmoke",
                      dependencies: ["BlockerKit"],
                      path: "Tests/BlockerKitSmoke"),
]

// 2. Make the app depend on it:
//
//    .executableTarget(
//        name: "Kite",
//        dependencies: ["BlockerKit"],
//        path: "Sources/Kite",
//        ...
//    ),
//
//    and `targets: [ ...your targets... ] + blockerTargets` (or paste them inline).
//
// 3. Bundle the data (scripts/build-app.sh), once per build:
//
//    ditto "Resources/Blocker" "Kite.app/Contents/Resources/Blocker"
//
//    That folder (2.4 MB) is everything BlockerKit reads from the bundle:
//    manifest.json, native-1.json.lzma, popup-1.json.lzma, advanced.txt.lzma,
//    scriptlets.json.lzma, extended-css.js.lzma, local-rules.txt, psl/*.bin,
//    licenses/. Regenerate it from ThirdParty/ with scripts/blocker-build-data.sh.
//
// 4. Add `.build-blocker/` to .gitignore (BlockerKit's own scratch builds).
