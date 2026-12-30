import UIKit
import WebKit

/// Handoff: each window advertises the page on screen (`NSUserActivityTypeBrowsingWeb`
/// with the page's URL), so a Mac or another device can continue it. Private tabs and
/// blank tabs advertise nothing. Also the activity type of "Open in New Window".
@MainActor
enum Handoff {
    /// "Open in New Window" (ContextMenus): SceneDelegate opens its `webpageURL`.
    static let openWindowType = "local.kite.browser.open-window"

    private static let observed = NSHashTable<BrowserViewController>.weakObjects()

    static func install() {
        let center = NotificationCenter.default
        center.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let scene = note.object as? UIWindowScene, let browser = browser(of: scene) else { return }
                attach(browser)
                update(browser)
            }
        }
    }

    static func browser(of scene: UIWindowScene) -> BrowserViewController? {
        scene.windows.lazy.compactMap { $0.rootViewController as? BrowserViewController }.first
    }

    private static func attach(_ browser: BrowserViewController) {
        guard !observed.contains(browser) else { return }
        observed.add(browser)
        browser.store.observe { [weak browser] event in
            guard let browser else { return }
            switch event {
            case .selected, .modeChanged, .reset: update(browser)
            case .tab(let tab, let change) where tab === browser.store.selected && (change == .url || change == .title): update(browser)
            default: break
            }
        }
    }

    /// The activity for a tab (nil: nothing to hand off).
    static func activity(for tab: Tab?) -> NSUserActivity? {
        guard let tab, !tab.isPrivate, !tab.isBlank else { return nil }
        let url = tab.features.readerSourceURL ?? tab.url
        guard let url, url.scheme == "http" || url.scheme == "https" else { return nil }
        let activity = NSUserActivity(activityType: NSUserActivityTypeBrowsingWeb)
        activity.webpageURL = url
        activity.title = tab.title.isEmpty ? url.host : tab.title
        activity.isEligibleForHandoff = true
        activity.isEligibleForSearch = false
        activity.isEligibleForPublicIndexing = false
        return activity
    }

    static func update(_ browser: BrowserViewController) {
        guard let scene = browser.view.window?.windowScene else { return }
        let next = activity(for: browser.store.selected)
        if let current = scene.userActivity, let next, current.webpageURL == next.webpageURL {
            if current.title != next.title { current.title = next.title; current.needsSave = true }
            return
        }
        scene.userActivity?.invalidate()
        scene.userActivity = next
        browser.userActivity = next
        if scene.activationState == .foregroundActive { next?.becomeCurrent() }
    }
}

// MARK: - "Search with <engine>" in the text selection menu

extension KiteWebView {
    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        TextSelectionSearch.add(to: builder, in: self)
    }
}

/// Safari's "Search Web" for selected text, with Kite's search engine named: opens the
/// search in a new tab next to the current one.
@MainActor
enum TextSelectionSearch {
    static func title(for engine: SearchEngine) -> String { "Search with \(engine.name)" }

    static func add(to builder: any UIMenuBuilder, in webView: KiteWebView) {
        guard builder.system == .context,
              webView.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil) else { return }
        let search = UIAction(title: title(for: Preferences.shared.searchEngine), image: UIImage(systemName: "magnifyingglass")) { [weak webView] _ in
            guard let webView else { return }
            FeatureWorld.run("window.getSelection().toString()", in: webView) { [weak webView] value in
                guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                      let tab = webView?.kiteTab, let store = tab.store else { return }
                let query = String(text.prefix(500))
                store.open(Preferences.shared.searchEngine.searchURL(for: query), isPrivate: tab.isPrivate,
                           select: true, afterCurrent: true, opener: tab)
            }
        }
        search.accessibilityIdentifier = "selection.search"
        let menu = UIMenu(identifier: UIMenu.Identifier("local.kite.browser.search-selection"), options: .displayInline, children: [search])
        if builder.menu(for: .lookup) != nil {
            builder.insertSibling(menu, afterMenu: .lookup)
        } else if builder.menu(for: .standardEdit) != nil {
            builder.insertSibling(menu, afterMenu: .standardEdit)
        }
    }
}
