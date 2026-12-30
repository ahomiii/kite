import UIKit

/// Several windows (iPad: side by side, Stage Manager; each scene has its own tabs).
/// A new window is asked for with an `NSUserActivity` of type `WindowActivity.type`;
/// it carries a URL to open, or the id of a tab to move (a tab dragged out of the tab
/// bar, "Move to New Window"): the tab moves with its web view, history and state.
@MainActor
enum WindowActivity {
    static let type = "local.kite.browser.window"

    /// A window that opens `url` (nil: a blank window).
    static func activity(opening url: URL?, isPrivate: Bool = false) -> NSUserActivity {
        let activity = NSUserActivity(activityType: type)
        var info: [String: Any] = ["private": isPrivate]
        if let url { info["url"] = url.absoluteString }
        activity.userInfo = info
        activity.title = "New Window"
        return activity
    }

    /// A window the tab moves into.
    static func activity(moving tab: Tab) -> NSUserActivity {
        let activity = NSUserActivity(activityType: type)
        var info: [String: Any] = ["tab": tab.id.uuidString, "private": tab.isPrivate]
        if let url = tab.url, !tab.isBlank { info["url"] = url.absoluteString }
        activity.userInfo = info
        activity.title = tab.title
        return activity
    }

    /// Handles a window activity in a new window's browser. Returns false for other
    /// activities (SceneDelegate then opens their web page URL).
    @discardableResult
    static func handle(_ activity: NSUserActivity, in browser: BrowserViewController) -> Bool {
        guard activity.activityType == type else { return false }
        let info = activity.userInfo ?? [:]
        let blanks = browser.store.visibleTabs.filter { $0.isBlank && !$0.hasWebView }
        if let id = (info["tab"] as? String).flatMap(UUID.init(uuidString:)),
           let source = TabLifecycle.shared.allStores.first(where: { $0 !== browser.store && $0.tab(id: id) != nil }),
           let tab = source.tab(id: id) {
            transfer(tab, from: source, to: browser.store, at: nil)
        } else if let url = (info["url"] as? String).flatMap(URL.init(string:)) {
            browser.store.open(url, isPrivate: info["private"] as? Bool ?? false)
        } else if info["private"] as? Bool == true {
            browser.store.open(nil, isPrivate: true)
        } else {
            return true
        }
        for blank in blanks where blank !== browser.store.selected {
            browser.store.close(blank)
        }
        return true
    }

    /// Moves a live tab between windows. A window left with no tabs of its own closes
    /// (Safari, when its only tab is dragged out).
    static func transfer(_ tab: Tab, from source: TabStore, to destination: TabStore, at index: Int?) {
        guard source !== destination else { return }
        let sourceEmptied = source.allTabs.count == 1
        let sourceBrowser = BrowserViewController.forStore(source)
        source.detach(tab)
        destination.attach(tab, at: index, select: true)
        if sourceEmptied, let session = sourceBrowser?.view.window?.windowScene?.session {
            UIApplication.shared.requestSceneSessionDestruction(session, options: nil)
        }
    }

    /// Asks iPadOS for a new window (on iPhone: false, the caller opens a tab instead).
    static func requestWindow(with activity: NSUserActivity, from browser: BrowserViewController) -> Bool {
        guard UIApplication.shared.supportsMultipleScenes else { return false }
        let options = UIScene.ActivationRequestOptions()
        options.requestingScene = browser.view.window?.windowScene
        let request = UISceneSessionActivationRequest(role: .windowApplication, userActivity: activity, options: options)
        UIApplication.shared.activateSceneSession(for: request) { error in
            NSLog("Kite: new window failed: \(error.localizedDescription)")
        }
        return true
    }
}

extension BrowserViewController {
    /// Opens `url` in a new window (iPhone: a new tab).
    func openInNewWindow(url: URL?, isPrivate: Bool = false) {
        if !WindowActivity.requestWindow(with: WindowActivity.activity(opening: url, isPrivate: isPrivate), from: self) {
            store.open(url, isPrivate: isPrivate)
        }
    }

    /// A new, blank window (⌘N).
    func newWindow() { openInNewWindow(url: nil) }

    /// Moves `tab` (with its page) into a new window.
    func moveToNewWindow(_ tab: Tab) {
        guard store.visibleTabs.count > 1 || store.allTabs.count > 1 else { return }
        _ = WindowActivity.requestWindow(with: WindowActivity.activity(moving: tab), from: self)
    }

    /// Closes this window (⇧⌘W); like Safari, its tabs close with it.
    func closeWindow() {
        guard let session = view.window?.windowScene?.session else { return }
        UIApplication.shared.requestSceneSessionDestruction(session, options: nil)
    }

    /// A copy of `tab` (same page and back/forward history) right after it.
    func duplicate(_ tab: Tab) {
        let copy = store.open(tab.url, isPrivate: tab.isPrivate, select: false, title: tab.title)
        copy.interactionState = (tab.webView?.interactionState as? Data) ?? tab.interactionState
        if let index = store.visibleTabs.firstIndex(where: { $0 === tab }) { store.move(copy, to: index + 1) }
        store.select(copy)
    }

    /// The window's title (app switcher, Stage Manager, the Window menu): the page's.
    func updateWindowTitle() {
        guard let scene = view.window?.windowScene else { return }
        let tab = store.selected
        let title: String
        if let tab, !tab.isBlank { title = tab.title.isEmpty ? tab.displayHost : tab.title }
        else { title = store.isPrivate ? "Private Browsing" : "New Tab" }
        if scene.title != title { scene.title = title }
    }
}
