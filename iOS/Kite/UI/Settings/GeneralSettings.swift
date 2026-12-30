import UIKit

/// The general settings sections (default browser, search, tabs, clearing history, bookmarks,
/// performance, advanced, about) and `Panels.showSettings`. Other parts of the app register
/// their own sections; `SettingsRegistry.Order` says where everything goes.
@MainActor
enum GeneralSettings {
    typealias Order = SettingsRegistry.Order
    /// Background tabs sleep after (minutes; 0 = never), as on the Mac.
    static let sleepMinutes = [30, 60, 180, 360, 720, 1440, 0]
    static let sleepTitles = ["After 30 Minutes", "After 1 Hour", "After 3 Hours", "After 6 Hours", "After 12 Hours", "After 1 Day", "Never"]

    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    /// "iPhone" or "iPad", for text that names this device.
    static var device: String { isPad ? "iPad" : "iPhone" }

    static func install() {
        Panels.showSettings = { browser in SettingsViewController.present(in: browser) }
        let prefs = Preferences.shared

        // Appearance joins this group (Appearance.swift).
        SettingsRegistry.register(order: Order.general) {
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .action(title: "Default Browser App", symbol: "arrow.up.forward.app", destructive: false) { _ in DefaultBrowser.openSettings() },
            ])
        }

        SettingsRegistry.register(order: Order.search) {
            SettingsRegistry.Section(title: "Search", footer: nil, rows: [
                .choice(title: "Search Engine", symbol: "magnifyingglass", options: SearchEngine.allCases.map(\.name),
                        get: { SearchEngine.allCases.firstIndex(of: prefs.searchEngine) ?? 0 },
                        set: { prefs.searchEngine = SearchEngine.allCases[$0] }),
                .toggle(title: "Search Engine Suggestions", symbol: "text.magnifyingglass",
                        get: { prefs.searchSuggestions }, set: { prefs.searchSuggestions = $0 }),
            ])
        }

        // Tabs: how they look, then how long they stay (Close Tabs joins at tabs + 5,
        // AutoCloseTabs.swift), then sleeping and restoring.
        SettingsRegistry.register(order: Order.tabs) {
            var rows: [SettingsRegistry.Row] = []
            if !isPad {
                rows.append(.choice(title: "Address Bar", symbol: "rectangle.bottomthird.inset.filled", options: ["Bottom", "Top"],
                                    get: { prefs.addressBarAtBottom ? 0 : 1 }, set: { prefs.addressBarAtBottom = $0 == 0 }))
            }
            rows.append(.toggle(title: "Show Full Website Address", symbol: "link", get: { prefs.showFullURL }, set: { prefs.showFullURL = $0 }))
            return SettingsRegistry.Section(title: "Tabs", footer: nil, rows: rows)
        }
        SettingsRegistry.register(order: Order.tabs + 10) {
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .choice(title: "Sleep Inactive Tabs", symbol: "moon.zzz", options: sleepTitles,
                        get: { sleepIndex(prefs.tabSleepMinutes) }, set: { prefs.tabSleepMinutes = sleepMinutes[$0] }),
                .toggle(title: "Restore Tabs on Launch", symbol: "arrow.clockwise.square", get: { prefs.restoreTabs }, set: { prefs.restoreTabs = $0 }),
            ], keywords: ["Memory", "Battery"], joinsPrevious: true)
        }

        // At the end of Privacy, as in Safari.
        SettingsRegistry.register(order: Order.clearHistory) {
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .action(title: "Clear History and Website Data", symbol: "trash", destructive: false) { controller in
                    let browser = BrowserViewController.all.first { $0.view.window === controller.view.window } ?? BrowserViewController.all.first
                    ClearHistoryViewController.present(from: controller, browser: browser)
                },
            ])
        }

        registerPerformance()

        // Passwords are imported from the Passwords list's menu (AutoFill).
        SettingsRegistry.register(order: Order.importExport) {
            SettingsRegistry.Section(title: "Bookmarks", footer: nil, rows: [
                .action(title: "Import Bookmarks…", symbol: "square.and.arrow.down", destructive: false) { BookmarkFiles.importBookmarks(from: $0) },
                .action(title: "Export Bookmarks…", symbol: "square.and.arrow.up", destructive: false) { BookmarkFiles.exportBookmarks(from: $0) },
            ])
        }

        SettingsRegistry.register(order: Order.advanced) {
            SettingsRegistry.Section(title: "Advanced", footer: nil, rows: [
                .toggle(title: "Web Inspector", symbol: "curlybraces", get: { prefs.webInspector }, set: { setWebInspector($0) }),
            ])
        }

        SettingsRegistry.register(order: Order.about) {
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .page(title: "About Kite", symbol: "info.circle", detail: { nil }, kiteHeader: true,
                      sections: { AboutKite.sections(improve: .shared) }),
            ])
        }
    }

    // MARK: Performance

    /// Settings ▸ Performance (the Mac's Performance ▸ Predictive preloading): the mode, what
    /// preloading did and forgetting it. Sleeping tabs is under Tabs, next to Close Tabs.
    private static func registerPerformance() {
        let prefs = Preferences.shared
        SettingsRegistry.register(order: Order.performance) {
            SettingsRegistry.Section(title: "Performance",
                footer: "In Performance mode, Kite may load a page before you open it, so a site or your search engine can see a visit or search you didn’t finish. Never in private tabs.",
                rows: PerformanceMode.allCases.filter { $0 != .balanced }.map { mode in   // Balanced: Mac only for now
                    .option(title: mode.title, subtitle: explanation(of: mode),
                            selected: { prefs.performanceMode == mode }, select: { prefs.performanceMode = mode })
                },
                keywords: ["Efficiency", "Preload", "Battery", "Speed"])
        }
        SettingsRegistry.register(order: Order.performance + 1) {
            var rows: [SettingsRegistry.Row] = []
            if prefs.performanceMode.preloads, let summary = PredictFeature.statsSummary {
                rows.append(.info(title: "Loaded Ahead of Time", detail: { summary }))
            }
            rows.append(.action(title: "Forget What Kite Learned", symbol: nil, destructive: true) { confirmForget(from: $0) })
            return SettingsRegistry.Section(title: nil, footer: nil, rows: rows)
        }
    }

    /// The Mac's one-line explanations, for this device.
    static func explanation(of mode: PerformanceMode) -> String {
        switch mode {
        case .efficiency: "Uses the least battery and memory. Pages load when you open them."
        case .balanced: "Pages load when you open them."
        case .performance: "Prioritizes speed. Kite learns how you browse on this \(device) and opens pages before you tap. Uses more battery, memory and data."
        }
    }

    private static func confirmForget(from controller: UIViewController) {
        let alert = UIAlertController(title: "Forget What Kite Learned?",
                                      message: "Kite forgets the habits it learned for loading pages ahead of time. Clearing your history does this too.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Forget", style: .destructive) { _ in
            PredictFeature.forget()
            NotificationCenter.default.post(name: SettingsRegistry.didChange, object: nil)
        })
        controller.present(alert, animated: true)
    }

    static func sleepIndex(_ minutes: Int) -> Int {
        if let exact = sleepMinutes.firstIndex(of: minutes) { return exact }
        if minutes <= 0 { return sleepMinutes.count - 1 }
        // A value set elsewhere: the nearest offered one.
        return sleepMinutes.indices.dropLast().min { abs(sleepMinutes[$0] - minutes) < abs(sleepMinutes[$1] - minutes) } ?? 2
    }

    // MARK: Advanced

    /// Applies to open tabs at once; new web views read the preference (Tab.install).
    static func setWebInspector(_ on: Bool) {
        Preferences.shared.webInspector = on
        WebInspector.applyToAll()
    }
}

/// Making Kite the default browser. iOS lists an app under Settings ▸ Apps ▸ Default
/// Apps ▸ Browser App only if it has Apple's `com.apple.developer.web-browser`
/// entitlement (requested from Apple; not in this project's entitlements). The row
/// opens the system settings there.
@MainActor
enum DefaultBrowser {
    static func openSettings() {
        var target = UIApplication.openSettingsURLString
        if #available(iOS 18.3, *) { target = UIApplication.openDefaultApplicationsSettingsURLString }
        if let url = URL(string: target) { UIApplication.shared.open(url) }
    }
}
