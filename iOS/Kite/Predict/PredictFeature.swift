import Foundation

/// Predictive preloading on iPhone and iPad ("Performance mode", docs/predictive-preload.md,
/// docs/ios-preload.md): the entry points the rest of the app calls. The mode itself is
/// `Preferences.shared.performanceMode` (Sources/Kite/Predict/PerformanceMode.swift, shared
/// with the Mac app); the parts are `Predict` (the gate), `AddressBarPrediction` (typing →
/// the shared SearchPredictor), `LinkPreload` (links on screen) and `Preloader` (hidden pages).
@MainActor
enum PredictFeature {
    /// At launch. In Efficiency this registers closures and one observer: no file is read, no
    /// timer, network monitor or page script starts until the mode is Performance.
    static func install() {
        #if DEBUG
        // Unit test runs: one temporary folder from the start. The shared predictor binds its
        // files when it is first used, which any test that types in the address bar can be.
        if BrowserData.isUnitTestRun, Predict.directoryForTesting == nil {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("KitePredictTests-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            Predict.directoryForTesting = url
        }
        #endif
        Predict.start()
        // Before the Preloader's own forgetter drops the hidden pages (it registers later).
        Predict.onForget { PreloadTraces.forget() }
        AddressBarPrediction.install()
        LinkPreload.install()
        AppLifecycle.shared.onDidEnterBackground { Predict.flush() }
    }

    /// Everything learned lives here (the nets' `*.net` files among it), as on the Mac.
    static var directory: URL { Predict.directory }

    /// Counters as on the Mac (`Predict.stats`): "loaded.<kind>" / "used.<kind>" (UserDefaults
    /// keys "predict.loaded.<kind>", "predict.used.<kind>") and the totals "pagesPreloaded",
    /// "pagesUsed", "tabsPreloaded", "tabsUsed".
    static var stats: [String: Int] { Predict.stats }

    /// Settings ▸ Performance: everything loaded ahead of time, "53 of 73 used (73 %)" as on the
    /// Mac (used never counts more than was loaded, per part). nil while nothing was loaded.
    static var statsSummary: String? {
        let stats = Predict.stats
        let pages = stats["pagesPreloaded"] ?? 0, tabs = stats["tabsPreloaded"] ?? 0
        let loaded = pages + tabs
        guard loaded > 0 else { return nil }
        let used = min(stats["pagesUsed"] ?? 0, pages) + min(stats["tabsUsed"] ?? 0, tabs)
        return "\(used) of \(loaded) used (\(Int((Double(used) * 100 / Double(loaded)).rounded())) %)"
    }

    /// Removes everything learned (Clear History and Website Data, Settings ▸ Performance).
    static func forget() { Predict.forget() }
}
