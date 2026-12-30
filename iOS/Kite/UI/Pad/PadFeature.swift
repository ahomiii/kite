import UIKit

/// iPad UI's launch hooks (FeatureList): the menu bar and window titles.
@MainActor
enum PadFeature {
    static func install() {
        KeyCommands.install()
        // Window titles also follow pages in compact windows (phone chrome).
        let title: (Tab) -> Void = { tab in
            guard let store = tab.store, store.selected === tab else { return }
            BrowserViewController.forStore(store)?.updateWindowTitle()
        }
        WebHooks.shared.didCommit.append(title)
        WebHooks.shared.didFinish.append(title)
    }
}

#if DEBUG
/// Screenshot and UI-test setups, from launch arguments (debug builds only):
/// `-KiteDemoTabs <n>` n sample tabs (records; the third one is shown),
/// `-KiteDemoPrivate YES` private browsing with three tabs, `-KiteDemoSidebar YES` the
/// sidebar open, `-KiteDemoDark YES` dark appearance, `-KiteDemoData YES` sample
/// favorites, history and suggestions when no data layer provides them,
/// `-KiteDemoCompactCycle YES` compact width after 2 s, regular again after 12 s,
/// `-KiteDemoQuery <text>` the address field focused with `text` typed (empty: just
/// focused), `-KiteDemoOverview YES` the tab overview, `-KiteSlowAnimations <speed>`
/// every animation slowed down (0.1: ten times slower), to check them for jumps.
@MainActor
enum PadDemo {
    static let sites: [(String, String)] = [
        ("Kite: a tiny, fast browser", "https://example.com/"),
        ("Wikipedia, the free encyclopedia", "https://www.wikipedia.org/"),
        ("Apple", "https://www.apple.com/"),
        ("GitHub: Let’s build from here", "https://github.com/"),
        ("The Verge", "https://www.theverge.com/"),
        ("Hacker News", "https://news.ycombinator.com/"),
        ("BBC News – Home", "https://www.bbc.com/news"),
        ("Swift.org – Welcome to Swift.org", "https://www.swift.org/"),
        ("WebKit", "https://webkit.org/"),
        ("Maps", "https://maps.apple.com/"),
        ("Reddit – Dive into anything", "https://www.reddit.com/"),
        ("Stack Overflow – Where Developers Learn", "https://stackoverflow.com/"),
    ]

    private static var applied = false

    static func apply(to chrome: PadChrome) {
        guard !applied else { return }
        applied = true
        let defaults = UserDefaults.standard
        let browser = chrome.browser
        let store = browser.store
        if defaults.bool(forKey: "KiteDemoDark") { browser.view.window?.overrideUserInterfaceStyle = .dark }
        if defaults.bool(forKey: "KiteDemoData") { installSampleData() }
        let count = defaults.integer(forKey: "KiteDemoTabs")
        if count > 0 {
            let blank = store.visibleTabs.filter { $0.isBlank && !$0.hasWebView }
            for index in 0..<count {
                let site = sites[index % sites.count]
                store.open(URL(string: site.1), isPrivate: false, select: false, title: site.0)
            }
            let shown = store.visibleTabs.filter { !$0.isBlank }
            if shown.count > 2 { store.select(shown[2]) } else if let first = shown.first { store.select(first) }
            for tab in blank { store.close(tab) }
        }
        if defaults.bool(forKey: "KiteDemoPrivate") {
            for site in sites.prefix(3) { store.open(URL(string: site.1), isPrivate: true, select: false, title: site.0) }
            store.setPrivate(true)
        }
        if defaults.bool(forKey: "KiteDemoSidebar") { chrome.setSidebar(open: true, animated: false) }
        let speed = defaults.float(forKey: "KiteSlowAnimations")
        if speed > 0 { browser.view.window?.layer.speed = speed }
        if let query = defaults.string(forKey: "KiteDemoQuery") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak chrome] in chrome?.demoType(query) }
        }
        if defaults.bool(forKey: "KiteDemoOverview") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak chrome] in chrome?.showTabOverview() }
        }
        // Compact width and back (a narrow Stage Manager / Split View window): the phone
        // chrome takes over, then the iPad chrome returns with the same tabs and insets.
        if defaults.bool(forKey: "KiteDemoCompactCycle") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak browser] in
                browser?.traitOverrides.horizontalSizeClass = .compact
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak browser] in
                browser?.traitOverrides.remove(UITraitHorizontalSizeClass.self)
            }
        }
    }

    private static func installSampleData() {
        let items = sites.compactMap { site in URL(string: site.1).map { SiteItem(title: site.0, url: $0) } }
        if DataSources.favorites().isEmpty { DataSources.favorites = { Array(items.prefix(6)) } }
        if DataSources.frequentlyVisited().isEmpty { DataSources.frequentlyVisited = { Array(items.dropFirst(6).prefix(4)) } }
        if DataSources.readingList().isEmpty { DataSources.readingList = { Array(items.suffix(3)) } }
        DataSources.suggestions = { text, store, completion in
            guard !text.isEmpty else { completion([]); return }
            let lower = text.lowercased()
            let matches = items.filter { $0.title.lowercased().contains(lower) || $0.url.absoluteString.contains(lower) }
            var results: [Suggestion] = []
            if let top = matches.first { results.append(Suggestion(kind: .topHit, title: top.title, url: top.url)) }
            results.append(Suggestion(kind: .search, title: text, query: text))
            for suffix in [" news", " review", " app"] { results.append(Suggestion(kind: .search, title: text + suffix, query: text + suffix)) }
            for match in matches.dropFirst().prefix(2) { results.append(Suggestion(kind: .history, title: match.title, url: match.url)) }
            if let tab = store.visibleTabs.first(where: { $0.title.lowercased().contains(lower) }) {
                results.append(Suggestion(kind: .openTab, title: tab.title, url: tab.url, tabID: tab.id))
            }
            completion(results)
        }
    }
}
#endif
