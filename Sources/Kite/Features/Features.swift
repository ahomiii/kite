import AppKit
import WebKit

// Brave features that are not part of the window chrome: reader mode, developer
// tools, view source, save page, picture in picture, the Brave sidebar with the
// reading list, profiles, site permissions, the task manager, importing from
// other browsers, the default-browser row and omnibox search keywords.
//
// The core calls the few hooks below; everything else is created lazily the
// first time it is used. Nothing here runs at launch apart from building a
// handful of menu items, and nothing runs while idle (no timers).

@MainActor
enum Features {
    /// AppDelegate, after launch (off the first-paint path).
    static func didFinishLaunching() {
        Profiles.didFinishLaunching()
        Onboarding.didFinishLaunching()   // first launch only: welcome, layout, import, default browser
        LoginSync.shared.didFinishLaunching()   // iCloud login sync (docs/login-sync.md)
    }

    /// WebEngine: preferences of every new configuration. Private WKPreferences
    /// flags (set through their `_set…:` setters by KVC), each checked first.
    static func configure(_ preferences: WKPreferences) {
        // Web Inspector + "Inspect Element" in the page's context menu: only with
        // developer tools on (off by default, see DevTools).
        if DevTools.isEnabled, preferences.responds(to: NSSelectorFromString("_setDeveloperExtrasEnabled:")) {
            preferences.setValue(true, forKey: "developerExtrasEnabled")
        }
        // Picture in picture is off by default in WKWebView on macOS.
        if preferences.responds(to: NSSelectorFromString("_setAllowsPictureInPictureMediaPlayback:")) {
            preferences.setValue(true, forKey: "allowsPictureInPictureMediaPlayback")
        }
        // Pages get the system's fonts only, as in Safari (fingerprinting defence: the fonts a
        // user installed identify them). Each web view's first load otherwise lists every
        // installed font on the main thread for its new web process: 25–35 ms at launch, for
        // every new tab and every restored or slept tab when it is first shown (2 ms without).
        if preferences.responds(to: NSSelectorFromString("_setShouldAllowUserInstalledFonts:")) {
            preferences.setValue(false, forKey: "shouldAllowUserInstalledFonts")
        }
    }

    /// Tab.makeWebView: a new web view exists.
    static func webViewCreated(_ webView: WKWebView, tab: Tab) {
        DevTools.apply(to: webView)
        WebsiteDarkMode.attach(webView, url: tab.url)
    }

    /// TabWebDelegate: a main-frame navigation committed.
    static func didCommit(_ webView: WKWebView, tab: Tab, navigation: WKNavigation?) {
        DevTools.apply(to: webView)   // Kite's own pages are never inspectable from outside
        ReaderMode.didCommit(tab: tab, webView: webView, navigation: navigation)
        PageActions.refresh(for: tab)
        LoginSync.shared.didCommit(webView, tab: tab)
        LinkNet.didCommit(webView)
    }

    /// TabWebDelegate: a main-frame navigation failed (provisionally or after commit).
    static func didFail(_ webView: WKWebView, tab: Tab, navigation: WKNavigation?) {
        ReaderMode.didFail(tab: tab, navigation: navigation)
    }

    /// TabWebDelegate: a main-frame load finished.
    static func didFinish(_ webView: WKWebView, tab: Tab) {
        PageActions.watch(tab.owner)
        ReaderMode.didFinish(tab: tab, webView: webView)
        TabSearch.index(tab, in: webView)
    }

    /// The autofill loader (Kite's isolated world, every frame): the user typed into the page
    /// (trusted `input` event, once per document). The tab is then protected from sleeping
    /// until its next navigation (TabLifecycle.protection).
    static func pageEdited(_ webView: WKWebView) {
        guard let tab = tab(for: webView), tab.webView === webView else { return }
        tab.hadUserEdits = true
    }

    /// KiteWebView.willOpenMenu: the page's context menu is about to open.
    static func willOpenMenu(_ menu: NSMenu, webView: WKWebView, event: NSEvent) {
        PageContextMenu.customize(menu, webView: webView, event: event)
    }

    // MARK: Lookup helpers

    static var frontController: BrowserWindowController? {
        (NSApp.delegate as? AppDelegate)?.frontController
    }

    static func controller(for webView: WKWebView) -> BrowserWindowController? {
        if let controller = webView.window?.windowController as? BrowserWindowController { return controller }
        return (NSApp.delegate as? AppDelegate)?.windows.first { tab(for: webView, in: $0) != nil }
    }

    /// The tab of a web view, including one shown outside the model (a Peek, a little window).
    static func tab(for webView: WKWebView) -> Tab? {
        if webView.window is LittleWindow { return LittleWindowController.tab(for: webView) }
        return controller(for: webView).flatMap { tab(for: webView, in: $0) }
    }

    private static func tab(for webView: WKWebView, in controller: BrowserWindowController) -> Tab? {
        if let target = controller.targetTab, target.webView === webView { return target }
        return controller.model.allTabs.first { $0.webView === webView }
    }

    /// The data store of this process's profile (see Profiles).
    static var dataStore: WKWebsiteDataStore { Profiles.dataStore }
}

/// Per-tab feature state, kept off the Tab class (weakly keyed).
@MainActor
final class TabFeatureState {
    /// Reader mode: the page looks like an article.
    var isReaderable = false
    /// Reader mode is showing for this tab.
    var readerActive = false
    /// The reader page's load (`loadSimulatedRequest`) while it is on its way:
    /// only that navigation's commit turns reader mode on.
    var readerPending: WKNavigation?
    var readerPendingURL: URL?
    /// Chromium: the reader page is being put in place of the article (ReaderMode.enterInPlace).
    var readerEntering = false
    /// URL of the original article while the reader view shows.
    var readerSourceURL: URL?
    /// The page has at least one <video>.
    var hasVideo = false

    private static let table = NSMapTable<Tab, TabFeatureState>.weakToStrongObjects()

    static func of(_ tab: Tab) -> TabFeatureState {
        if let state = table.object(forKey: tab) { return state }
        let state = TabFeatureState()
        table.setObject(state, forKey: tab)
        return state
    }

    static func existing(_ tab: Tab) -> TabFeatureState? { table.object(forKey: tab) }
}

/// The isolated JavaScript world Kite's own scripts use (features, passwords, page
/// fullscreen), so pages can't see or tamper with them. One world for all of them: each
/// world a frame runs scripts in costs that frame its own global object and DOM
/// wrappers (measured ~0.35 MB per world per frame).
@MainActor
enum FeatureWorld {
    static let world = WKContentWorld.world(name: "Kite")

    /// Loads a bundled script from Resources/Pages (cached after first use).
    private static var cache: [String: String] = [:]
    static func script(_ path: String) -> String? {
        if let cached = cache[path] { return cached }
        guard let text = BundledPages.data(path).flatMap({ String(data: $0, encoding: .utf8) }) else { return nil }
        cache[path] = text
        return text
    }

    static func run(_ source: String, in webView: WKWebView, completion: (@MainActor (Any?) -> Void)? = nil) {
        webView.evaluateJavaScript(source, in: nil, in: world) { result in
            switch result {
            case .success(let value): completion?(value)
            case .failure: completion?(nil)
            }
        }
    }
}

/// HTML escaping for pages we generate.
func htmlEscape(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&#39;")
}
