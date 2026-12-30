import AppKit
import WebKit

/// Predictive preloading and performance on Chromium tabs (docs/chromium-engine.md, "Preloading and performance").
///
/// The Preloader (Predict/Preloader.swift) stays engine-neutral and decides *what* loads; this file is what it
/// needs from the engine for Chromium pages:
/// - which engine a preload uses (`engine(for:)`: `EngineMode.engine(for:isPrivate:)` of the target, so streaming
///   sites stay on WebKit in Automatic mode),
/// - hidden pages (`makeHiddenPage`): a Chromium tab of the normal tabs window, marked `temporary` (never a
///   "recently closed" tab of the engine), muted, never frozen; adoption moves that same `ChromiumWebView` into
///   the tab, so the page is never loaded twice. For a link or a typed address in a live Chromium tab it starts
///   with a native copy of that tab's history, so the preloaded
///   page is the entry after the current one and Back from it works, the way WebKit's carried back/forward list
///   does; the document the base tab showed (`ChromiumWebView.documentNumber`) stands for WebKit's back/forward
///   item in the Preloader's "still the same page" checks,
/// - the spare tab (`prepareSpare`/`takeSpare`): a blank tab made ahead (`openTab("")`) plus a warm renderer
///   (`warmSpareRenderer`), which the next new Chromium tab takes,
/// - hover (`statusText`, the engine's hovered-link reports) and press (`pressMonitor`) of links in Chromium pages,
///   which WebKit reports through its UI delegate and `KiteWebView.mouseDown`,
/// - preconnect (`preconnect`): a `<link rel=preconnect>` in Kite's own bridge page (never in the user's page: it
///   would see what they type),
/// - the profile's own "preload pages" setting following the performance mode (`applyMode`).
@MainActor
enum ChromiumPreload {
    // MARK: Start

    private static var started = false

    /// From engineDidStart: the press monitor and the mode mapping.
    static func start() {
        guard !started else { return }
        started = true
        pressMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .otherMouseDown]) { event in
            MainActor.assumeIsolated { pressed(event) }
            return event
        }
        Predict.onModeChange { _ in applyMode() }
    }

    /// Chromium's own preloading (`ACProfile.preloadPages`: speculation rules, its link preconnects and DNS
    /// prefetch) is on exactly when Kite's is (`Predict.allowed`: Performance, not in Low Power Mode …). Efficiency
    /// and Balanced load and connect nothing ahead of time, so neither does the engine.
    static func applyMode() {
        guard ChromiumRuntime.shared.isStarted, let profile = ChromiumRuntime.shared.defaultProfile else { return }
        let preload = Predict.allowed
        if profile.preloadPages != preload { ArdiaCore.set(profile as AnyObject, "preloadPages", preload) }
        if !preload { dropSpare() }
    }

    // MARK: Which engine

    /// The engine a page loaded ahead of time for `url` uses: the one a tab opening it would use.
    static func engine(for url: URL) -> EngineMode.Engine {
        guard EngineMode.running != .webkit, ChromiumRuntime.shared.isStarted else { return .webkit }
        return EngineMode.engine(for: url, isPrivate: false)
    }

    // MARK: Hidden pages

    /// What a hidden page carries: the live tab whose history it started with, and the document it showed then.
    private final class Carry {
        weak var base: ChromiumWebView?
        let document: Int
        let url: URL?
        let index: Int
        @MainActor init(base: ChromiumWebView, index: Int) {
            self.base = base
            document = base.documentNumber
            url = base.url
            self.index = index
        }
    }
    private static let carried = NSMapTable<ChromiumWebView, Carry>.weakToStrongObjects()

    /// A hidden Chromium page for the Preloader (nil: the engine couldn't make one, the page loads in WebKit).
    /// `base`: the live tab's web view the page is opened from; a Chromium one gives the page its history.
    static func makeHiddenPage(carrying base: WKWebView?) -> ChromiumWebView? {
        let runtime = ChromiumRuntime.shared
        guard runtime.isStarted, let profile = runtime.profile(isPrivate: false),
              let window = runtime.tabsWindow(isPrivate: false) else { return nil }
        var tab: ACTab?
        var carry: Carry?
        if let base = base as? ChromiumWebView, let index = base.navigationEntries.firstIndex(where: \.current) {
            // A URL-only restore loses the page state of every entry, including the search
            // results. Clone the controller without loading the source page. Loading the
            // destination in the clone drops its forward list just like a normal click.
            tab = runtime.openingOwnTab { window.duplicateTab?(base.page, profile: profile, foreground: false) ?? nil }
            if tab?.tabId != nil { carry = Carry(base: base, index: index) } else { tab = nil }
        }
        if tab == nil {
            tab = takeSpare() ?? runtime.openingOwnTab { window.openTab?("", profile: profile, foreground: false) ?? nil }
        }
        guard let tab else { return nil }
        let configuration = WebEngine.shared.makeChromiumConfiguration(isPrivate: false)
        let view = ChromiumWebView(page: tab, window: window as? NSObject, configuration: configuration, isPrivate: false)
        ArdiaCore.set(tab as AnyObject, "temporary", true)
        if let base = base as? ChromiumWebView { tab.setTemporarySource?(base.page) }
        if let carry { carried.setObject(carry, forKey: view) }
        made += 1
        return view
    }

    /// The hidden page started with a live tab's history (case 2 of the Preloader).
    static func carries(_ hidden: WKWebView?) -> Bool {
        guard let hidden = hidden as? ChromiumWebView else { return false }
        return carried.object(forKey: hidden) != nil
    }

    /// The live tab `current` still shows the document the hidden page's history was taken from (WebKit: its
    /// back/forward list's current item is still the carried one).
    static func carriedDocumentIsCurrent(_ hidden: WKWebView?, in current: WKWebView) -> Bool {
        guard let hidden = hidden as? ChromiumWebView, let carry = carried.object(forKey: hidden),
              let current = current as? ChromiumWebView else { return false }
        return carry.base === current && carry.document == current.documentNumber && carry.url == current.url
            && current.navigationEntries.firstIndex(where: \.current) == carry.index
    }

    /// `current` committed another document since the hidden page took its history.
    static func committedSince(_ hidden: WKWebView?, in current: WKWebView) -> Bool {
        guard let hidden = hidden as? ChromiumWebView, let carry = carried.object(forKey: hidden),
              let current = current as? ChromiumWebView, carry.base === current else { return false }
        return carry.document != current.documentNumber
    }

    /// A tab took the hidden page over (Preloader.didAdopt): it is an ordinary tab of the engine from now on.
    static func didAdopt(_ webView: WKWebView, by tab: Tab) {
        guard let view = webView as? ChromiumWebView else { return }
        if let source = carried.object(forKey: view)?.base, source.kiteTab === tab {
            view.carryScrollPositions(from: source)
        }
        ArdiaCore.set(view.page as AnyObject, "temporary", false)
        view.page.setTemporarySource?(nil)
        carried.removeObject(forKey: view)
        adopted += 1
    }

    // MARK: Documents the user typed into

    private static let editedDocuments = NSMapTable<ChromiumWebView, NSNumber>.weakToStrongObjects()

    /// The user typed into `webView`'s page (LinkPreload's `edited`). False for a WebKit page.
    static func documentEdited(_ webView: WKWebView) -> Bool {
        guard let view = webView as? ChromiumWebView else { return false }
        editedDocuments.setObject(NSNumber(value: view.documentNumber), forKey: view)
        return true
    }

    static func isEdited(_ webView: WKWebView) -> Bool {
        guard let view = webView as? ChromiumWebView, let number = editedDocuments.object(forKey: view) else { return false }
        return number.intValue == view.documentNumber
    }

    // MARK: Evaluating in Kite's world

    /// `evaluateJavaScript(expression, in: nil, in: world)` with its value in both engines (Chromium runs
    /// isolated-world scripts as function bodies: the expression is returned).
    static func evaluate(_ expression: String, in webView: WKWebView, world: WKContentWorld,
                         completion: @escaping @MainActor (Any?) -> Void) {
        guard let view = webView as? ChromiumWebView else {
            webView.evaluateJavaScript(expression, in: nil, in: world) { result in
                MainActor.assumeIsolated { completion(try? result.get()) }
            }
            return
        }
        Task { @MainActor in
            completion(try? await view.callAsync("return (\(expression));", arguments: [:], frame: nil, world: PageWorld(world)))
        }
    }

    // MARK: Spare tab

    private static var spare: ACTab?
    private static var spareExpiry: DispatchWorkItem?

    /// The user is about to open a page in a new tab (WebEngine.prepareSpareWebView): a blank Chromium tab made
    /// ahead and a warm renderer for its first page. At most one, never private, dropped after 60 s, on memory
    /// pressure and outside Performance.
    static func prepareSpare() {
        let runtime = ChromiumRuntime.shared
        guard EngineMode.running != .webkit, runtime.isStarted, Predict.allowed, spare == nil,
              let profile = runtime.profile(isPrivate: false), let window = runtime.tabsWindow(isPrivate: false) else { return }
        guard let tab = runtime.openingOwnTab({ window.openTab?("", profile: profile, foreground: false) ?? nil }) else { return }
        ArdiaCore.set(tab as AnyObject, "temporary", true)
        if Tab.mutesAllPages { ArdiaCore.set(tab as AnyObject, "muted", true) }
        profile.warmSpareRenderer?()   // after the blank tab took one: this one is for the tab's first real page
        spare = tab
        let expiry = DispatchWorkItem { MainActor.assumeIsolated { dropSpare() } }
        spareExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: expiry)
        sparesMade += 1
    }

    /// The spare tab, for a new Chromium tab (nil: none ready).
    static func takeSpare() -> ACTab? {
        spareExpiry?.cancel()
        spareExpiry = nil
        guard let tab = spare else { return nil }
        spare = nil
        guard !(tab.closed ?? true) else { return nil }
        ArdiaCore.set(tab as AnyObject, "temporary", false)
        sparesTaken += 1
        return tab
    }

    static func dropSpare() {
        spareExpiry?.cancel()
        spareExpiry = nil
        spare?.closeNow?()
        spare = nil
    }

    static var hasSpare: Bool { spare != nil }

    // MARK: Hover and press

    /// The engine's hovered-link report ("" when the pointer left a link): what WebKit's
    /// `mouseDidMoveOverElement` gives TabWebDelegate (the status bubble, the link a press preloads, hover
    /// preloading and preconnect).
    static func statusText(_ text: String, in view: ChromiumWebView) {
        guard let tab = view.kiteTab, tab.webView === view, !Preloader.isHidden(view) else { return }
        let link = text.isEmpty ? nil : URL(string: text)
        tab.hoveredLink = link
        let scheme = link?.scheme?.lowercased()
        let preloadable = scheme == "https" || scheme == "http" ? link : nil
        tab.preloadableLink = preloadable
        Preconnect.hover(link, preloads: preloadable != nil, in: view, of: tab)
    }

    private static var pressMonitor: Any?

    /// The button goes down on a link of a Chromium page (left or middle, as `KiteWebView.pressedLink`): its
    /// page starts loading now and the click a moment later takes it over.
    private static func pressed(_ event: NSEvent) {
        guard event.type == .leftMouseDown || event.buttonNumber == 2, event.clickCount == 1, Predict.mode.preloads else { return }
        let flags = event.modifierFlags
        guard !flags.contains(.control), !flags.contains(.option) || flags.contains(.command),
              let content = event.window?.contentView else { return }
        let point = content.superview.map { $0.convert(event.locationInWindow, from: nil) } ?? event.locationInWindow
        var hit = content.hitTest(point)
        while let view = hit, !(view is ChromiumWebView) { hit = view.superview }
        guard let view = hit as? ChromiumWebView, let tab = view.kiteTab, tab.webView === view,
              let link = tab.preloadableLink else { return }
        Preloader.shared.pressLink(link, in: view, of: tab)
        presses += 1
    }

    #if DEBUG
    static func pressedForTesting(_ event: NSEvent) { pressed(event) }
    #endif

    // MARK: Preconnect

    /// Opens a connection to `url`'s origin in the normal profile's network context, from Kite's bridge page (an
    /// extension page of Kite's: no site sees it). Private tabs get none (another network context).
    static func preconnect(_ url: URL, isPrivate: Bool) {
        guard !isPrivate, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return }
        let origin = "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
        let code = "(() => { const l = document.createElement('link'); l.rel = 'preconnect'; l.href = \(ChromiumScripts.json(origin));"
            + " (document.head || document.documentElement).appendChild(l); setTimeout(() => l.remove(), 10000); return true; })()"
        ChromiumBridge.shared.run(code) { _ in }
        preconnects += 1
    }

    /// Closes `view`'s page once it is in no window (at most 5 s from now).
    static func closeWhenOffScreen(_ view: ChromiumWebView, deadline: Date = Date().addingTimeInterval(5)) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            MainActor.assumeIsolated {
                if view.window == nil || Date() > deadline { view.closePage() } else { closeWhenOffScreen(view, deadline: deadline) }
            }
        }
    }

    // MARK: Memory

    /// Memory pressure (TabLifecycle): the spare goes. The engine gives memory back by itself (it hears macOS's
    /// pressure too); critical pressure sleeps tabs through Tab.discard (ChromiumSleep).
    static func memoryPressure() {
        guard started else { return }
        applyMode()
        // The end of Predict's pause doesn't post a mode or power change.
        DispatchQueue.main.asyncAfter(deadline: .now() + Predict.memoryPressureCooldown) { applyMode() }
    }

    // MARK: Counters (self-tests, the benchmark)

    private(set) static var made = 0
    private(set) static var adopted = 0
    private(set) static var sparesMade = 0
    private(set) static var sparesTaken = 0
    private(set) static var presses = 0
    private(set) static var preconnects = 0
}

/// Sleeping Chromium tabs (Tab.discard): the page is discarded in place (`ACTab.discard`: its renderer goes, the
/// tab keeps its whole history and page state in the engine) and the view is kept, so waking the tab reloads
/// that page with its scroll position and form state, as Chromium's own sleeping tabs do. A discard the engine
/// refuses (a page that asks before leaving) closes the tab as before; its history is in the session either way.
@MainActor
enum ChromiumSleep {
    private final class Entry {
        weak var tab: Tab?
        let view: ChromiumWebView
        init(tab: Tab, view: ChromiumWebView) { self.tab = tab; self.view = view }
    }
    private static var slept: [UUID: Entry] = [:]

    /// Asks the engine to put a page to sleep that nobody chose to: Chromium's own rules for it, and Ardia's (a call,
    /// an upload or download under way, a live connection, something typed, a page that asks before leaving). False:
    /// it stays awake. `sleep` then keeps the page, which is discarded already. How long the tab was unused is Kite's
    /// to say (TabLifecycle), so the engine is not asked to wait longer.
    static func sleepIfUnused(_ view: ChromiumWebView) -> Bool {
        guard let kept = view.page.sleepIfUnused?(for: 0) else { return true }   // an engine without it: as before
        if view.page.discarded == true { return true }
        lastKept = kept.map(\.intValue)
        return false
    }
    /// Why the last page that stayed awake did (the engine's numbers).
    private(set) static var lastKept: [Int] = []

    /// Puts `webView` to sleep for `tab`; false when it isn't a Chromium page or the engine refused.
    static func sleep(_ webView: WKWebView, tab: Tab) -> Bool {
        guard let view = webView as? ChromiumWebView, !(view.page.closed ?? true) else { return false }
        prune()
        guard view.page.discarded == true || view.page.discard?() == true || view.page.discarded == true else { return false }
        slept[tab.id] = Entry(tab: tab, view: view)
        return true
    }

    /// The discarded page of `tab`. Tab resumes it after reconnecting its observers.
    static func wake(_ tab: Tab) -> ChromiumWebView? {
        guard let entry = slept.removeValue(forKey: tab.id) else { return nil }
        guard !(entry.view.page.closed ?? true) else { return nil }
        // A discarded tab keeps its configuration and missed any mode change in
        // installInOpenTabs. Register the handlers before the new document starts.
        let contents = entry.view.configuration.userContentController
        LinkPreload.install(on: contents, isPrivate: tab.isPrivate, chromium: true)
        LinkNet.install(on: contents, isPrivate: tab.isPrivate)
        return entry.view
    }

    /// The tab closed: its discarded page goes too.
    static func forget(_ tab: Tab) {
        slept.removeValue(forKey: tab.id)?.view.closePage()
    }

    static func isSleeping(_ tab: Tab) -> Bool { slept[tab.id] != nil }

    /// Pages of tabs that are gone (closed without `forget`).
    private static func prune() {
        for (id, entry) in slept where entry.tab == nil {
            slept[id] = nil
            entry.view.closePage()
        }
    }
}

extension WKWebView {
    /// Nothing of the page's own committed yet (a tab woken and slept again before its page arrived): the tab
    /// keeps its address instead of a history. WebKit: no back/forward item; Chromium: no web page in its history.
    @MainActor var kiteCommittedNothing: Bool {
        if let view = self as? ChromiumWebView {
            return !view.navigationEntries.contains { ["http", "https", "data"].contains($0.url.scheme?.lowercased() ?? "") }
        }
        return backForwardList.currentItem == nil
    }
}
