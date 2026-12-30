import UIKit

/// The iPhone UI's hooks: the start page and the tab overview (both chromes use them).
@MainActor
enum PhoneUI {
    static func install() {
        StartPageFactory.make = { browser in StartPageController(browser: browser) }
        Panels.showTabOverview = { browser in TabOverviewController.present(from: browser) }
        #if DEBUG
        UITestSupport.install()
        #endif
    }
}

#if DEBUG

/// Hooks for the UI tests (only with their launch arguments, never in normal use):
/// `-KiteUIDemo YES` fills the start page and suggestions with sample sites (the data layer
/// is someone else's, and tests must not depend on it); `-KiteTestURLs "<url> <url>"` opens
/// those pages (data: URLs, no network) one tab each after launch.
@MainActor
enum UITestSupport {
    private static let defaults = UserDefaults.standard
    static var demo: Bool { defaults.bool(forKey: "KiteUIDemo") }

    static func install() {
        applyDemoDataIfRequested()
        if let list = defaults.string(forKey: "KiteTestURLs") {
            let urls = list.split(separator: " ").compactMap { URL(string: String($0)) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { open(urls) }
        }
    }

    private static func open(_ urls: [URL]) {
        guard let browser = BrowserViewController.all.first else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { open(urls) }
            return
        }
        for (index, url) in urls.enumerated() {
            // One after the other, so each page draws and leaves a snapshot behind.
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(index) * 2.0) {
                if index == 0 { browser.openInTab(url) } else { browser.store.open(url) }
            }
        }
    }

    /// Sample data (sets the data sources once; called again before they are read, in
    /// case another part installed its own after this one).
    static func applyDemoDataIfRequested() {
        guard demo else { return }
        func site(_ title: String, _ url: String) -> SiteItem { SiteItem(title: title, url: URL(string: url)!) }
        let favorites = [
            site("Apple", "https://www.apple.com/"), site("Wikipedia", "https://www.wikipedia.org/"),
            site("GitHub", "https://github.com/"), site("The Verge", "https://www.theverge.com/"),
            site("YouTube", "https://www.youtube.com/"), site("Hacker News", "https://news.ycombinator.com/"),
            site("Maps", "https://maps.apple.com/"), site("Figma", "https://www.figma.com/"),
        ]
        let frequent = [
            site("BBC News", "https://www.bbc.com/news"), site("Reddit", "https://www.reddit.com/"),
            site("Swift Forums", "https://forums.swift.org/"), site("Kite", "https://kite.example/"),
        ]
        let reading = [
            SiteItem(title: "The quiet craft of building a fast browser", url: URL(string: "https://blog.example.com/fast-browser")!),
            SiteItem(title: "Liquid Glass, explained", url: URL(string: "https://design.example.org/liquid-glass")!),
        ]
        DataSources.favorites = { favorites }
        DataSources.frequentlyVisited = { frequent }
        DataSources.readingList = { reading }
        DataSources.privacyReport = { PrivacyReport(blockedTotal: 9_412, blockedLast7Days: 1_284, sitesProtected: 37, topBlocked: []) }
        DataSources.suggestions = { text, store, completion in
            let lower = text.lowercased()
            var results: [Suggestion] = []
            let all = favorites + frequent
            if let hit = all.first(where: { ($0.url.host ?? "").replacingOccurrences(of: "www.", with: "").hasPrefix(lower) || $0.title.lowercased().hasPrefix(lower) }) {
                results.append(Suggestion(kind: .topHit, title: hit.title, url: hit.url))
            }
            for tab in store.visibleTabs where !tab.isBlank && tab.title.lowercased().contains(lower) {
                results.append(Suggestion(kind: .openTab, title: tab.title, url: tab.url, tabID: tab.id))
            }
            for item in all where item.title.lowercased().contains(lower) && item.url != results.first?.url {
                results.append(Suggestion(kind: .history, title: item.title, url: item.url))
            }
            results.append(Suggestion(kind: .search, title: text, query: text))
            for extra in [" news", " app", " review"] { results.append(Suggestion(kind: .search, title: text + extra, query: text + extra)) }
            completion(results)
        }
    }
}
#else
/// Release builds: no test hooks (the start page and suggestions still call this).
enum UITestSupport {
    static func applyDemoDataIfRequested() {}
}
#endif

/// Dropping a link or text on the address bar opens it (a link) or searches for it (text),
/// as in Safari; both chromes. Not while the field is being edited (the text field takes
/// the drop there), and not for Kite's own tabs and tiles being dragged (they carry their
/// object; a link dragged out of a page doesn't).
@MainActor
final class AddressBarDrop: NSObject, UIDropInteractionDelegate {
    private let isEditing: () -> Bool
    private let open: (String) -> Void

    init(isEditing: @escaping () -> Bool, open: @escaping (String) -> Void) {
        self.isEditing = isEditing
        self.open = open
    }

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        !isEditing() && session.items.count == 1 && session.localDragSession?.items.first?.localObject == nil
            && (session.canLoadObjects(ofClass: NSURL.self) || session.canLoadObjects(ofClass: NSString.self))
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        UIDropProposal(operation: .copy)
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        if session.canLoadObjects(ofClass: NSURL.self) {
            _ = session.loadObjects(ofClass: NSURL.self) { [weak self] objects in
                if let url = objects.first as? URL { self?.open(url.absoluteString) }
            }
        } else {
            _ = session.loadObjects(ofClass: NSString.self) { [weak self] objects in
                guard let text = (objects.first as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
                self?.open(String(text.prefix(2048)))
            }
        }
    }
}

/// Pull to refresh on a page, as Safari on iPhone and iPad (both chromes attach it).
@MainActor
enum PullToRefresh {
    static func attach(to webView: KiteWebView) {
        let scrollView = webView.scrollView
        guard scrollView.refreshControl == nil else { return }
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak webView, weak refresh] _ in
            webView?.tab?.reload()
            // A reload that never starts (offline, a hung page) must not leave it spinning.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { refresh?.endRefreshing() }
        }, for: .valueChanged)
        scrollView.refreshControl = refresh
    }
}
