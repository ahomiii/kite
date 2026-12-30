import UIKit

extension Preferences {
    /// Settings ▸ Close Tabs: days a tab may go unviewed before it closes (0: manually).
    var closeTabsAfterDays: Int { get { defaults.integer(forKey: AutoCloseTabs.key) } set { set(newValue, for: AutoCloseTabs.key) } }
}

/// Safari's Close Tabs (Manually / After One Day / After One Week / After One Month), the
/// iPhone and iPad form of the Mac's tab archiving (`arcArchiveAfterHours`). A tab closes
/// when it hasn't been looked at for that long: `Tab.lastActive`, stamped whenever it
/// leaves the screen or the app leaves the foreground and saved with the session, so the
/// time is real time across launches (a day means a day, as in Safari). Checked a few
/// seconds after launch, on each return to the foreground and when the setting changes;
/// never the tab on screen in any window, a private tab, or one playing audio. Closed tabs
/// go to Recently Closed (⇧⌘T, long-press +).
@MainActor
enum AutoCloseTabs {
    nonisolated static let key = "closeTabsAfterDays"
    static let days = [0, 1, 7, 30]
    static let titles = ["Manually", "After One Day", "After One Week", "After One Month"]

    static func install() {
        // In the Tabs group (GeneralSettings), before Sleep Inactive Tabs.
        SettingsRegistry.register(order: SettingsRegistry.Order.tabs + 5) {
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .choice(title: "Close Tabs", symbol: "xmark.square", options: titles,
                        get: { days.firstIndex(of: Preferences.shared.closeTabsAfterDays) ?? 0 },
                        set: { Preferences.shared.closeTabsAfterDays = days[$0] }),
            ], joinsPrevious: true)
        }
        AppLifecycle.shared.onWillEnterForeground { sweep() }
        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { note in
            guard (note.userInfo?["key"] as? String) == key else { return }
            MainActor.assumeIsolated { _ = sweep() }
        }
        // Well after the first frame (restored tabs are records; closing them costs little).
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { MainActor.assumeIsolated { _ = sweep() } }
    }

    /// Closes the tabs unviewed for longer than the setting. Returns how many closed.
    @discardableResult
    static func sweep(now: Date = Date(), stores: [TabStore]? = nil) -> Int {
        let days = Preferences.shared.closeTabsAfterDays
        guard days > 0 else { return 0 }
        let limit = TimeInterval(days) * 86_400
        var closed = 0
        for store in stores ?? TabLifecycle.shared.allStores {
            // The normal tab each list shows (or shows again when it is back on screen), and
            // pinned tabs (Safari keeps them), stay.
            let shown = store.selectedNormalTabs
            let doomed = store.tabs.filter { tab in
                !shown.contains { $0 === tab } && !tab.isPinned && now.timeIntervalSince(tab.lastActive) >= limit
                    && !(tab.webView.map(WebKitPrivate.isPlayingAudio) ?? false)
            }
            for tab in doomed { store.close(tab) }
            closed += doomed.count
        }
        return closed
    }
}
