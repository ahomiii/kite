import os
import UIKit
import WebKit
import BlockerKit

/// The preload engine on iPhone and iPad (docs/predictive-preload.md, docs/ios-preload.md):
/// loads the pages the user is about to open in hidden web views, which a tab then takes over.
/// The Mac's engine (Sources/Kite/Predict/Preloader.swift) with the same rules, on iOS tabs: the
/// predictors decide *what*; this file decides whether it is allowed and does it. Every rule of
/// the spec is enforced here: `Predict.allowed` at every entry, never private tabs,
/// `isSafeToPreload`, the budget, one rate limit for every kind of load, drops on memory
/// warnings, in the background and in Efficiency.
///
/// What loads hidden (`Kind`):
/// - `.bar`: typing in the address field (`preloadPages`, from the shared SearchPredictor): up to
///   5 URLs best first, those marked load hidden (up to 3), the rest get `Preconnect.hint`.
/// - `.newTab`: what the user usually opens from a new tab page (NewTabPredictor's counts).
/// - `.press`: a finger (or the pointer's button) went down on a link (LinkPreload's script).
/// - `.hover`: iPad with a pointer: it rested 65 ms on a link that cannot be an action.
/// - `.result` / `.next`: a search page's first result, a "next page" link, once on screen.
/// - `.visible`: the best one or two links on screen once scrolling stopped (`LinkRanking`).
///
/// On an expensive network (cellular, a hotspot) only the first typing guess and a pressed link
/// load; everything else only opens its connection.
///
/// A hidden page is a real `Tab` with no store: the tab's own `TabWebDelegate` policy path (ad
/// blocker, link tracking protection, content rules, site preferences) applies to it, and it is
/// in no tab list, session, history or snapshot. Its UI delegate is `PreloaderGuard`; dialogs,
/// permissions, sign-in, window.open, downloads, external apps, fullscreen, picture in picture
/// and failed loads drop it (TabWebDelegate's hooks). It is muted and lays out at the page
/// area's size.
///
/// Adoption (`adopt(_:into:)` from `Tab.load`, `intercepts` from TabWebDelegate's policy for a
/// link tap): (1) a tab without a web view (a new tab) simply takes the hidden one; (2) a tab
/// that shows a page takes it only if the hidden web view was given that tab's back/forward
/// list before loading (WebKit SPI, `WebKitPrivate.carryBackForwardList`) and the tab did not
/// navigate since, so Back still goes to the page it showed (reloaded: its back/forward cache
/// stayed in the old web view). Adoption records the visit, runs the commit hooks the hidden
/// page held back and lets saved passwords fill again. A page that has painted shows at once;
/// one that has not keeps the previous page on screen until it paints (no blank flash).
@MainActor
final class Preloader {
    /// Made by the first prediction: Efficiency never creates one, and the hooks in Tab,
    /// TabWebDelegate and TabLifecycle cost a nil check then.
    private(set) static var instance: Preloader?
    static var shared: Preloader {
        if let instance { return instance }
        let made = Preloader()
        instance = made
        return made
    }

    /// Lifetimes and limits (docs: "Lifetimes"); tests shorten them.
    struct Timings {
        /// A page after its reason ended (the bar closed without opening it, the pointer left its link).
        var pageGrace: TimeInterval = 12
        /// A typing page after the bar opened something else.
        var commitGrace: TimeInterval = 1
        /// A pressed link that was not tapped (the finger scrolled, the page handled the tap itself).
        var pressGrace: TimeInterval = 3
        /// Anything loaded ahead of time and not needed for this long goes, whatever the callers say.
        var maxUnused: TimeInterval = 60
        /// Hidden pages alive at once (`memoryBudget`).
        var budget = Timings.memoryBudget
        /// Rule 8: every hidden load counts, a pressed link too.
        var rateWindow: TimeInterval = 60
        var rateLimit = 60
        var searchLimit = 20
        var siteLimit = 12
        /// Typing: the best guess loads at once, the next ones once the list held this long.
        var laterGuesses: TimeInterval = 0.15
        /// A link pressed this recently may be taken over by a script's navigation to it.
        var pressWindow: TimeInterval = 1.5
        /// The app process must have this much headroom before its jetsam limit
        /// (`os_proc_available_memory`, 0 = unknown: the simulator) for a new hidden page.
        var minAvailableMemory: UInt64 = 200 << 20
        /// Links on screen loaded hidden at once (`.visible`).
        var visibleLoads = 2

        /// Hidden pages by the device's memory: 3 with 8 GB or more, 2 with 6 GB, 1 below. A
        /// hidden page is a web content process of its own (50 to 200 MB on real sites), and
        /// iOS ends background apps, then this one, when memory runs short: on a 4 GB iPhone
        /// one hidden page next to the tab on screen is what fits without pushing other apps out.
        static let memoryBudget: Int = {
            let gigabytes = Double(ProcessInfo.processInfo.physicalMemory) / Double(1 << 30)
            return gigabytes >= 7.5 ? 3 : gigabytes >= 5.5 ? 2 : 1
        }()
    }
    var timings = Timings()

    private init() {
        Predict.onModeChange { [weak self] mode in if !mode.preloads { self?.dropAll(.mode) } }
        Predict.onForget { [weak self] in
            self?.visitedHTTPHosts.removeAll()
            self?.selfNavigatingOrigins.removeAll()
            self?.dropAll(.forget)
        }
        // A page adopted before it painted kept the previous one on screen: it goes once the new one paints.
        WebHooks.shared.firstPaint.append { tab in Preloader.instance?.uncover(tab) }
        WebHooks.shared.didFinish.append { tab in Preloader.instance?.uncover(tab) }
    }

    /// Why a hidden page was dropped (tests read `lastDrop`).
    enum DropReason: String {
        case replaced, requested, unused, mode, forget, memoryPressure, stale, adopted
        case dialog, permission, signIn, passkey, window, print, fullscreen, pictureInPicture
        case download, externalApp, failed, closed
        /// `Predict.allowed` turned false (Low Power Mode, heat, Low Data Mode, the background).
        case disallowed
        /// The network became expensive: only what it allows stays.
        case expensive
        /// The hidden page went somewhere rule 4 would not have let it start.
        case unsafe
        /// The budget was full, or memory too short.
        case evicted
        /// Its link is no longer on screen, or its tab no longer the one shown.
        case offScreen
    }
    private(set) var lastDrop: DropReason?

    enum Kind: String {
        case bar, newTab, hover, press, result, next, visible
        var isLink: Bool { self == .hover || self == .press || self == .result || self == .next || self == .visible }
        var isTyping: Bool { self == .bar || self == .newTab }
        /// May load on an expensive network.
        var loadsOnExpensiveNetwork: Bool { self == .bar || self == .press }
    }

    // MARK: Rules

    /// Rule 2: never for private tabs (the window in private mode).
    private static func mayPredict(in store: TabStore) -> Bool { !store.isPrivate }

    /// Rule 4: https always; http only to a host in the user's history; never anything else;
    /// never a URL whose path or query has a word that changes something (log out, delete,
    /// pay…), as a whole word, also inside camelCase or with -/_ ("sign-out", "deleteAccount").
    static func isSafeToPreload(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else { return false }
        switch scheme {
        case "https": break
        case "http": guard instance?.visitedHTTPHosts.contains(host) == true else { return false }
        default: return false
        }
        return !changesSomething(url)
    }

    static let stateChangingWords: Set<String> = [
        "logout", "signout", "logoff", "signoff", "delete", "remove", "unsubscribe", "checkout", "pay", "purchase", "confirm", "cancel",
        // Session and account switches (Netflix's /SwitchProfile?tkn=…, sign-in hand-overs): loading one hidden
        // changes the session the open tab runs on, and that tab reloads (the Mac's list).
        "switch", "switchprofile", "profile", "oauth", "sso", "callback", "authorize", "revoke", "verify", "activate",
        "deactivate", "reset", "tkn", "token", "csrf", "nonce",
    ]

    static func changesSomething(_ url: URL) -> Bool {
        let query = (url.query ?? "").replacingOccurrences(of: "+", with: " ")
        let words = Self.words(url.path + " " + (query.removingPercentEncoding ?? query))
        if words.contains(where: stateChangingWords.contains) { return true }
        for (word, next) in zip(words, words.dropFirst()) where (next == "out" || next == "off") && (word == "sign" || word == "log") { return true }
        return false
    }

    /// Lowercased words: split at anything not a letter or digit and at camelCase humps.
    private static func words(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var previousLower = false
        for character in text {
            guard character.isLetter || character.isNumber else {
                if !current.isEmpty { words.append(current.lowercased()); current = "" }
                previousLower = false
                continue
            }
            if character.isUppercase, previousLower, !current.isEmpty { words.append(current.lowercased()); current = "" }
            current.append(character)
            previousLower = character.isLowercase
        }
        if !current.isEmpty { words.append(current.lowercased()) }
        return words
    }

    /// Hosts of http pages known to be in history (lowercased): filled by a history lookup the
    /// first time an http URL is to load and by adoptions; emptied by `Predict.forget()`.
    private var visitedHTTPHosts: Set<String> = []
    private var lookingUp: URL?

    private func lookUpHost(of url: URL, then retry: @escaping @MainActor () -> Void) {
        guard let host = url.host?.lowercased(), lookingUp?.absoluteString != url.absoluteString else { return }
        lookingUp = url
        HistoryStore.shared.list(query: "//" + host + (url.port.map { ":\($0)" } ?? "") + "/", limit: 20, offset: 0) { rows in
            let found = rows.contains { $0.url.host?.lowercased() == host }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let instance = Preloader.instance, instance.lookingUp?.absoluteString == url.absoluteString else { return }
                    instance.lookingUp = nil
                    if found { instance.visitedHTTPHosts.insert(host); retry() }
                }
            }
        }
    }

    /// The page area of `store`'s window (a hidden page lays out once, at the size it is shown at).
    private static func pageSize(in store: TabStore) -> CGSize {
        if let size = BrowserViewController.forStore(store)?.pageContainer.bounds.size, size.width > 0, size.height > 0 { return size }
        if let size = store.selected?.webView?.bounds.size, size.width > 0, size.height > 0 { return size }
        return CGSize(width: 390, height: 844)
    }

    // MARK: Pages

    @MainActor
    final class Page {
        /// The URL as requested; `loadURL` after link tracking protection (adoption matches either).
        let url: URL
        var loadURL: URL
        var kind: Kind
        let isSearch: Bool
        weak var store: TabStore?
        let host: Tab
        /// Case (2): the tab whose list the hidden web view carries, its web view and that list's
        /// current item (the page is the entry after it).
        weak var base: Tab?
        weak var baseWebView: WKWebView?
        weak var baseItem: WKBackForwardListItem?
        /// Links: the page that shows the link (its script reports whether it is still on screen).
        weak var source: WKWebView?
        var pressed: Date?
        var lastNeeded = Date()
        let started = Date()
        var expiry: DispatchWorkItem?
        var expiresAt = Date.distantFuture
        var uiGuard: PreloaderGuard?
        var fullscreen: NSKeyValueObservation?
        var sessionScript: WKUserScript?
        /// The commit / finish TabWebDelegate held back (they run at adoption).
        var committed = false
        var finished = false

        init(url: URL, kind: Kind, isSearch: Bool, store: TabStore, host: Tab) {
            self.url = url
            loadURL = url
            self.kind = kind
            self.isSearch = isSearch
            self.store = store
            self.host = host
        }
    }

    private(set) var pages: [Page] = []

    private var starts: [(date: Date, isSearch: Bool, site: String)] = []

    private func rateAllows(_ url: URL, isSearch: Bool) -> Bool {
        let now = Date()
        starts.removeAll { now.timeIntervalSince($0.date) >= timings.rateWindow }
        guard starts.count < timings.rateLimit else { return false }
        if isSearch, starts.lazy.filter(\.isSearch).count >= timings.searchLimit { return false }
        let site = Self.site(url)
        return site.isEmpty || starts.lazy.filter { $0.site == site }.count < timings.siteLimit
    }

    private static func site(_ url: URL?) -> String {
        let host = (url?.host ?? "").lowercased()
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private func page(for url: URL, in store: TabStore) -> Page? {
        pages.first { $0.store === store && (Self.sameTarget($0.url, url) || Self.sameTarget($0.loadURL, url)) && $0.host.hasWebView }
    }

    // MARK: Typing

    /// Typing (from the shared SearchPredictor): `urls` best first (up to 5); `load[i]` for the
    /// ones to load hidden, `searches[i]` for search results pages. This window's typing pages
    /// not in `urls` go at once.
    func preloadPages(_ urls: [URL], in store: TabStore, load: [Bool], searches: [Bool] = []) {
        guard Predict.allowed, Self.mayPredict(in: store), !urls.isEmpty else {
            drop(where: { $0.kind.isTyping && $0.store === store }, .replaced)
            return
        }
        let call = TypingCall(urls: urls, load: load, searches: searches, store: store)
        let repeated = lastTyping == call
        lastTyping = call
        laterGuesses?.cancel()
        laterGuesses = nil
        drop(where: { page in page.kind.isTyping && page.store === store && !urls.contains { Self.sameTarget($0, page.url) } }, .replaced)
        WebEngine.shared.prepareSpareWebView(isPrivate: false)
        let base = Self.base(in: store)
        let expensive = Predict.networkExpensive
        var searchLoads = pages.contains { $0.kind.isTyping && $0.store === store && $0.isSearch } ? 1 : 0
        var started = 0
        var deferred = false
        for (index, url) in urls.prefix(5).enumerated() {
            // An expensive network: the first guess only.
            var wanted = index < load.count && load[index] && (!expensive || index == 0)
            let isSearch = (index < searches.count && searches[index]) || Self.isSearchResults(url)
            if let existing = page(for: url, in: store) {
                if existing.kind.isLink, existing.base !== base { dropPage(existing, .replaced) } else {
                    if existing.kind != .press { existing.kind = .bar }
                    touch(existing, for: timings.maxUnused)
                    if wanted { started += 1 }
                    continue
                }
            }
            if wanted, isSearch {
                if searchLoads > 0 { wanted = false } else { searchLoads += 1 }
            }
            guard wanted else { Preconnect.hint(url, in: store); continue }
            if started > 0, !repeated {
                deferred = true
                Preconnect.hint(url, in: store)
                continue
            }
            guard Self.isSafeToPreload(url) else {
                Preconnect.hint(url, in: store)
                if url.scheme?.lowercased() == "http", !Self.changesSomething(url), url.host?.isEmpty == false {
                    lookUpHost(of: url) { [weak self, weak store] in
                        guard let self, let store, let last = self.lastTyping, last.store === store else { return }
                        self.lastTyping = nil
                        self.preloadPages(last.urls, in: store, load: last.load, searches: last.searches)
                    }
                }
                continue
            }
            if startPage(url, kind: .bar, isSearch: isSearch, in: store, base: base) { started += 1 } else { Preconnect.hint(url, in: store) }
        }
        if deferred {
            let work = DispatchWorkItem { [weak self, weak store] in
                MainActor.assumeIsolated {
                    guard let self, let store, let last = self.lastTyping, last == call, Predict.allowed else { return }
                    self.laterGuesses = nil
                    self.preloadPages(last.urls, in: store, load: last.load, searches: last.searches)
                }
            }
            laterGuesses = work
            DispatchQueue.main.asyncAfter(deadline: .now() + timings.laterGuesses, execute: work)
        }
    }

    private struct TypingCall: Equatable {
        let urls: [URL]
        let load: [Bool]
        let searches: [Bool]
        weak var store: TabStore?

        static func == (a: TypingCall, b: TypingCall) -> Bool {
            a.store === b.store && a.urls == b.urls && a.load == b.load && a.searches == b.searches
        }
    }

    private var laterGuesses: DispatchWorkItem?
    private var lastTyping: TypingCall?

    /// A search engine's results page: the host and path of one of Kite's engines
    /// (`SearchEngine`) or search keywords (`SearchKeywords`), over https, with a query. No name
    /// heuristic: any site can call a page "search" and give it a `q`, and a search results page
    /// is where links to other sites may load (`hoverLoads`).
    static func isSearchResults(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), url.query?.isEmpty == false else { return false }
        return searchResultsPlaces.contains(host + (url.path.isEmpty ? "/" : url.path))
    }

    /// "host/path" of every built-in engine's and search keyword's results page.
    private static let searchResultsPlaces: Set<String> = {
        let urls = SearchEngine.allCases.map { $0.searchURL(for: "kite") }
            + SearchKeywords.engines.compactMap { URL(string: $0.template.replacingOccurrences(of: "%s", with: "kite")) }
        return Set(urls.compactMap { url in
            guard url.query != nil, let host = url.host?.lowercased() else { return nil }
            return host + (url.path.isEmpty ? "/" : url.path)
        })
    }()

    /// May the hidden page of `tab` go on to `url` (a redirect, a script)? Rule 4 as for its
    /// first URL; plain http also on the host it was asked for (with or without "www.").
    ///
    /// A page loaded for a link stays on the link's site: a server that redirects a link to another
    /// site (an affiliate "/go/deal", a click counter) would set that site's cookies and count a tap
    /// nobody made. Chrome cancels a link prerender the same way (`kCrossSiteRedirectInInitialNavigation`).
    /// What the user typed may redirect anywhere, as when they open it.
    static func isSafeNavigation(_ url: URL, ofHidden tab: Tab) -> Bool {
        let page = instance?.pages.first(where: { $0.host === tab })
        if let page, page.kind.isLink, !sameSite(url, page.url) { return false }
        if isSafeToPreload(url) { return true }
        guard url.scheme?.lowercased() == "http", !changesSomething(url), let page else { return false }
        return !site(url).isEmpty && site(url) == site(page.url)
    }

    /// Same registrable domain (eTLD+1, BlockerKit's Public Suffix List).
    static func sameSite(_ a: URL, _ b: URL) -> Bool {
        guard let a = a.host, let b = b.host, !a.isEmpty, !b.isEmpty else { return false }
        return SiteIdentity.registrableDomain(a) == SiteIdentity.registrableDomain(b)
    }

    /// A hidden page never sends a form or anything but a GET (a page that submits itself: a
    /// sign-in hand-over, a consent step): that is the page acting for a user who is not there.
    /// Chrome: `kFormSubmitWhenPrerendering`.
    static func sendsSomething(_ action: WKNavigationAction) -> Bool {
        if action.navigationType == .formSubmitted || action.navigationType == .formResubmitted { return true }
        return (action.request.httpMethod ?? "GET").uppercased() != "GET"
    }

    func typingEnded(in store: TabStore) {
        lookingUp = nil
        for page in pages where page.kind.isTyping && page.store === store { schedule(page, after: timings.pageGrace) }
    }

    /// The bar is about to open what the user picked: a page for it is adopted at once, the
    /// others were wrong guesses and go after `commitGrace`.
    func committed(in store: TabStore) {
        lookingUp = nil
        for page in pages where page.kind.isTyping && page.store === store {
            schedule(page, after: min(timings.commitGrace, max(0, page.expiresAt.timeIntervalSinceNow)))
        }
    }

    /// `Predict.allowed` turned false: everything loaded ahead of time goes now.
    static func disallowed() {
        instance?.dropAll(.disallowed)
    }

    /// The network became expensive: only the first typing guess and pressed links stay.
    func networkBecameExpensive() {
        lastTyping = nil
        laterGuesses?.cancel()
        laterGuesses = nil
        let typing = pages.filter { $0.kind == .bar }
        for page in typing.dropFirst() { dropPage(page, .expensive) }
        drop(where: { !$0.kind.loadsOnExpensiveNetwork }, .expensive)
    }

    /// The same page for a load: `absoluteString`, or the same once scheme and host are
    /// lowercased, an empty path is "/" and a default port is left out. Path, query, fragment
    /// and scheme must match.
    static func sameTarget(_ a: URL, _ b: URL) -> Bool {
        if a.absoluteString == b.absoluteString { return true }
        func normalised(_ url: URL) -> String? {
            guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
            c.scheme = c.scheme?.lowercased()
            c.percentEncodedHost = c.percentEncodedHost?.lowercased()
            if c.percentEncodedPath.isEmpty { c.percentEncodedPath = "/" }
            if (c.scheme == "https" && c.port == 443) || (c.scheme == "http" && c.port == 80) { c.port = nil }
            return c.string
        }
        guard let left = normalised(a) else { return false }
        return left == normalised(b)
    }

    /// The tab whose back/forward list a hidden page carries: the selected one, if it shows a page.
    private static func base(in store: TabStore) -> Tab? {
        guard let tab = store.selected, tab.hasWebView, !tab.isPrivate else { return nil }
        return tab
    }

    /// Starts a hidden load of `url` (already checked against rule 4). False when the rate
    /// limit, the budget or memory leaves no room.
    @discardableResult
    private func startPage(_ url: URL, kind: Kind, isSearch: Bool, in store: TabStore, base: Tab?,
                           source: WKWebView? = nil, referrer: String? = nil, sessionStorage: String? = nil) -> Bool {
        guard rateAllows(url, isSearch: isSearch), Self.memoryAllows(timings.minAvailableMemory),
              makeRoom(for: kind, in: store) else { return false }
        let configuration = WebEngine.shared.makeConfiguration(isPrivate: false)
        // A script's window.open reaches PreloaderGuard (which drops the page) instead of
        // failing silently; set back at adoption.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        // A web view out of the window still loads to the end and lays out (WebKit's default
        // for such views would suspend it); set back to `.suspend` at adoption.
        configuration.preferences.inactiveSchedulingPolicy = .none
        let host = Tab(url: nil, isPrivate: false)
        let page = Page(url: url, kind: kind, isSearch: isSearch, store: store, host: host)
        page.source = source
        if let sessionStorage, let origin = Self.origin(url) {
            let script = "(() => { if (location.origin !== \(Self.jsString(origin)) || sessionStorage.length) return;"
                + " try { for (const [k, v] of \(sessionStorage)) sessionStorage.setItem(k, v); } catch (_) {} })();"
            let user = WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
            configuration.userContentController.addUserScript(user)
            page.sessionScript = user
        }
        let webView = KiteWebView(frame: CGRect(origin: .zero, size: Self.pageSize(in: store)), configuration: configuration)
        host.adopt(webView)
        WebKitPrivate.setPageMuted(webView, true)
        webView.setAllMediaPlaybackSuspended(true)
        let uiGuard = PreloaderGuard { [weak self, weak page] reason in
            guard let self, let page, self.pages.contains(where: { $0 === page }) else { return }
            self.dropPage(page, reason)
        }
        page.uiGuard = uiGuard
        webView.uiDelegate = uiGuard
        page.fullscreen = webView.observe(\.fullscreenState, options: .new) { [weak self, weak page] view, _ in
            MainActor.assumeIsolated {
                guard let self, let page, self.pages.contains(where: { $0 === page }), view.fullscreenState != .notInFullscreen else { return }
                self.dropPage(page, .fullscreen)
            }
        }
        pages.append(page)
        if let base, let live = base.webView, let item = live.backForwardList.currentItem {
            if WebKitPrivate.carryBackForwardList(from: live, to: webView) {
                page.base = base
                page.baseWebView = live
                page.baseItem = item
            } else if webView.backForwardList.currentItem != nil {
                dropPage(page, .stale)   // a list arrived, but not that one: never let it reach a tab
                return false
            }
        }
        let target = WebHooks.shared.rewriteUserURL?(host, url) ?? url   // link tracking protection, as Tab.load
        page.loadURL = target
        host.url = target
        var request = URLRequest(url: target)
        if let referrer { request.setValue(referrer, forHTTPHeaderField: "Referer") }
        // What Chrome sends with a speculative load: the server may tell it apart or decline it.
        request.setValue(Self.purpose, forHTTPHeaderField: "Sec-Purpose")
        #if DEBUG
        // Tests: a page that must not reach a real server (a search engine's results page)
        // is decided and counted, but not requested.
        if Self.skipLoadForTesting?(target) != true { webView.load(request) }
        #else
        webView.load(request)
        #endif
        starts.append((Date(), isSearch, Self.site(url)))
        schedule(page, after: kind == .press ? timings.pressGrace : timings.maxUnused)
        Predict.count(.pagesPreloaded)
        Predict.count(kind: kind.rawValue, used: false)
        if kind.isLink || kind == .newTab { startSweeping() }
        if kind.isLink { LinkPreload.watch(source) }
        return true
    }

    /// The `Sec-Purpose` of every hidden load.
    static let purpose = "prefetch;prerender"

    /// The app process's headroom before its jetsam limit (0: unknown, as in the simulator).
    static func memoryAllows(_ minimum: UInt64) -> Bool {
        let available = UInt64(os_proc_available_memory())
        return available == 0 || available >= minimum
    }

    /// Frees a slot when the budget is full: of the pages a `kind` load may push out, the one
    /// needed longest ago goes. A pressed link (the tap follows) pushes out anything but another
    /// pressed link; typing pushes out links, the new tab page's guess and another window's
    /// typing, never this window's better guesses; the other kinds only each other. False when
    /// nothing may go.
    private func makeRoom(for kind: Kind, in store: TabStore) -> Bool {
        while pages.count >= timings.budget {
            let candidates = pages.filter { page in
                switch kind {
                case .press: page.kind != .press
                case .bar: page.kind != .press && !(page.kind == .bar && page.store === store)
                default: page.kind != .press && page.kind != .bar
                }
            }
            guard let page = candidates.min(by: { $0.lastNeeded < $1.lastNeeded }) else { return false }
            dropPage(page, .evicted)
        }
        return true
    }

    private func touch(_ page: Page, for seconds: TimeInterval) {
        page.lastNeeded = Date()
        schedule(page, after: seconds)
    }

    private func schedule(_ page: Page, after seconds: TimeInterval) {
        page.expiry?.cancel()
        let work = DispatchWorkItem { [weak self, weak page] in
            MainActor.assumeIsolated {
                guard let self, let page, self.pages.contains(where: { $0 === page }) else { return }
                self.dropPage(page, .unused)
            }
        }
        page.expiry = work
        page.expiresAt = Date().addingTimeInterval(seconds)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func drop(where condition: (Page) -> Bool, _ reason: DropReason) {
        for page in pages where condition(page) { dropPage(page, reason) }
    }

    private func dropPage(_ page: Page, _ reason: DropReason) {
        guard let index = pages.firstIndex(where: { $0 === page }) else { return }
        pages.remove(at: index)
        lastDrop = reason
        page.expiry?.cancel()
        page.fullscreen = nil
        // Never opened: its site's cookies and storage go too, unless the user has that site
        // (Forget handles the pages it drops itself).
        if reason != .forget { PreloadTraces.noteUnopened([page.url, page.loadURL, page.host.webView?.url]) }
        page.host.sleep()   // stops loading; the web view and its process go
        if page.kind.isLink { LinkPreload.watch(page.source) }
        // Most drops happen inside one of the hidden tab's delegate methods: the tab (which owns
        // its TabWebDelegate) and the guard go once WebKit has returned from it.
        Task { @MainActor in withExtendedLifetime(page) {} }
    }

    // MARK: Links

    /// Origins whose pages handle their own links (a tap followed by history.pushState to
    /// another path): not loaded ahead of time any more in this run.
    private var selfNavigatingOrigins: Set<String> = []

    /// Path segments of same-origin viewer routes (Instagram Stories, Reels and Direct; Netflix
    /// browse, watch and SwitchProfile) that break when cold-loaded in a hidden muted web view
    /// without the live page's state, and can change the session the open tab runs on (the Mac's list).
    static let skipSameOriginSegments: Set<String> = [
        "stories", "reels", "direct", "messages", "notifications", "compose", "switchprofile", "browse", "watch",
    ]

    /// Documents the user typed into: nothing of theirs is loaded ahead of time or taken over.
    private let editedDocuments = NSHashTable<WKBackForwardListItem>.weakObjects()

    static func origin(_ url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        return scheme + "://" + host + (url.port.map { ":\($0)" } ?? "")
    }

    static func jsString(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8)
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    /// The page script: a tap on a link in `webView`'s page was followed by a change of its URL
    /// without a page load (the site handles its own links).
    func selfNavigated(_ webView: WKWebView) {
        guard let origin = Self.origin(webView.url) else { return }
        selfNavigatingOrigins.insert(origin)
        drop(where: { $0.kind.isLink && $0.source === webView }, .stale)
    }

    /// The page script: the user typed into `webView`'s page.
    func documentEdited(_ webView: WKWebView) {
        guard let item = webView.backForwardList.currentItem else { return }
        editedDocuments.add(item)
        drop(where: { $0.kind.isLink && $0.baseWebView === webView && $0.kind != .press }, .stale)
    }

    static func isEdited(_ webView: WKWebView) -> Bool {
        guard let instance, let item = webView.backForwardList.currentItem else { return false }
        return instance.editedDocuments.contains(item)
    }

    /// Files a link may point to: never loaded as a page ahead of time.
    private static let fileExtensions: Set<String> = [
        "pdf", "zip", "dmg", "pkg", "exe", "msi", "iso", "gz", "tgz", "bz2", "xz", "rar", "7z", "apk", "ipa",
        "mp4", "mov", "m4v", "webm", "mkv", "avi", "mp3", "m4a", "wav", "flac", "ogg",
        "jpg", "jpeg", "png", "gif", "webp", "heic", "svg", "csv", "xls", "xlsx", "doc", "docx", "ppt", "pptx",
    ]

    /// The link `url` in `webView`'s page (tab `tab`) may load hidden: Performance, a normal
    /// tab on screen and not typed into, a web page that is not this one and no file, rule 4,
    /// not a site that handles its own links, and the network allows `kind`.
    private func linkAllowed(_ url: URL, kind: Kind, in webView: WKWebView, of tab: Tab) -> TabStore? {
        guard Predict.allowed, kind.loadsOnExpensiveNetwork || !Predict.networkExpensive,
              let store = tab.store, Self.mayPredict(in: store), !tab.isPrivate, tab.webView === webView,
              store.selected === tab, webView.window != nil, !Self.isHidden(webView), !Self.isEdited(webView),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              !Self.fileExtensions.contains(url.pathExtension.lowercased()), Self.isSafeToPreload(url) else { return nil }
        if let here = webView.url, Self.withoutFragment(here) == Self.withoutFragment(url) { return nil }
        if let origin = Self.origin(url), origin == Self.origin(webView.url) {
            if selfNavigatingOrigins.contains(origin) { return nil }
            if url.pathComponents.contains(where: { Self.skipSameOriginSegments.contains($0.lowercased()) }) { return nil }
        }
        return store
    }

    static func withoutFragment(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        components.fragment = nil
        return components.string ?? url.absoluteString
    }

    /// The Referer a hidden load sends: the page's URL to its own origin, nothing to another one.
    static func referrer(for url: URL, from page: URL?) -> String? {
        guard let page, let from = page.scheme?.lowercased(), from == "https" || from == "http",
              origin(url) == origin(page) else { return nil }
        return withoutFragment(page)
    }

    /// A link that cannot be an action: on the page's own site without a query (an article, a
    /// section), or a result on a search results page. Others only get their connection opened
    /// (loading every link would follow one-tap links in e-mails and GET links that do something).
    ///
    /// Never a link with a query to another site: a hidden load is started by Kite, so it carries
    /// even SameSite=Strict cookies and no cross-site Referer, which would turn any page into a
    /// request forgery against another site. A link to another site without a query loads only
    /// from a built-in engine's results page (the results, which the page cannot choose freely);
    /// elsewhere it only gets its connection opened.
    static func hoverLoads(_ url: URL, from page: URL?) -> Bool {
        guard let page else { return false }
        if isSearchResults(page) { return site(url) != site(page) && url.query == nil }
        return site(url) == site(page) && url.query == nil
    }

    /// What every link kind (hover, press, a result, the next page, links on screen) may load:
    /// `hoverLoads`; for the next page also the same path on the same site with another query
    /// (`?page=2`, an engine's next results page), never another path with a query (a vote or
    /// delete link marked rel=next).
    static func linkLoads(_ url: URL, kind: Kind, from page: URL?) -> Bool {
        if hoverLoads(url, from: page) { return true }
        guard kind == .next, let page else { return false }
        return site(url) == site(page) && url.path == page.path
    }

    private var hovered: [ObjectIdentifier: URL] = [:]

    /// iPad with a pointer: it rested on `url` (nil: on no link) in `webView`'s page.
    func hoverLink(_ url: URL?, in webView: WKWebView, of tab: Tab) {
        let key = ObjectIdentifier(webView)
        if let previous = hovered[key], url.map({ !Self.sameTarget($0, previous) }) ?? true {
            hovered[key] = nil
            for page in pages where page.kind == .hover && page.source === webView && Self.sameTarget(page.url, previous) {
                schedule(page, after: min(timings.pageGrace, max(0, page.expiresAt.timeIntervalSinceNow)))
            }
        }
        guard let url else { return }
        guard Self.hoverLoads(url, from: webView.url), let store = linkAllowed(url, kind: .hover, in: webView, of: tab) else {
            Preconnect.hint(url, webView: webView)
            return
        }
        hovered[key] = url
        if let existing = page(for: url, in: store) {
            if existing.base === tab || existing.base == nil { touch(existing, for: timings.maxUnused); return }
            dropPage(existing, .replaced)
        }
        startLink(url, kind: .hover, in: store, from: webView, of: tab)
    }

    /// A finger (or the pointer's button) went down on `url` in `webView`'s page: the tap follows.
    func pressLink(_ url: URL, in webView: WKWebView, of tab: Tab) {
        lastPressTab = tab
        cancelledPress = nil
        guard let store = linkAllowed(url, kind: .press, in: webView, of: tab) else { return }
        // Another site's link (or one with a query): only its connection, never a hidden load.
        guard Self.linkLoads(url, kind: .press, from: webView.url) else { Preconnect.hint(url, webView: webView); return }
        if let existing = page(for: url, in: store) {
            existing.kind = .press
            existing.pressed = Date()
            touch(existing, for: timings.pressGrace)
            return
        }
        startLink(url, kind: .press, in: store, from: webView, of: tab)
    }

    /// The press turned into a scroll (the page's pointer was cancelled): no tap follows.
    func pressCancelled(_ url: URL, in webView: WKWebView) {
        cancelledPress = url
        drop(where: { $0.kind == .press && $0.source === webView && Self.sameTarget($0.url, url) }, .replaced)
    }

    private weak var lastPressTab: Tab?
    /// A press that became a scroll before its page started (its sessionStorage still being read).
    private var cancelledPress: URL?

    /// The page script found a search page's first result or a "next page" link on screen.
    func linkCandidate(_ url: URL, kind: Kind, in webView: WKWebView, of tab: Tab) {
        guard kind == .result || kind == .next, Self.linkLoads(url, kind: kind, from: webView.url),
              let store = linkAllowed(url, kind: kind, in: webView, of: tab) else { return }
        if let existing = page(for: url, in: store) {
            if existing.base === tab { existing.lastNeeded = Date() }
            return
        }
        startLink(url, kind: kind, in: store, from: webView, of: tab)
    }

    /// The page script: the links on screen once scrolling stopped. The best one or two (by
    /// `LinkRanking`'s fixed rules) load hidden; the next few get their connection opened.
    /// Pages loaded for earlier picks of this page that are no longer picked go.
    func visibleLinks(_ links: [LinkRanking.Link], viewport: CGSize, in webView: WKWebView, of tab: Tab) {
        guard Predict.allowed, let pageURL = webView.url else { return }
        let visited = Set((webView.backForwardList.backList + webView.backForwardList.forwardList).map { Self.withoutFragment($0.url) })
        let ranked = LinkRanking.rank(links, viewport: viewport, page: pageURL, visited: visited)
        let loads = Predict.networkExpensive ? [] : Array(LinkRanking.picks(ranked).prefix(timings.visibleLoads))
        let picked = Set(loads.map(\.url.absoluteString))
        drop(where: { $0.kind == .visible && $0.source === webView && !picked.contains($0.url.absoluteString) }, .replaced)
        for link in ranked.filter({ !picked.contains($0.url.absoluteString) }).prefix(4) {
            Preconnect.hint(link.url, webView: webView)
        }
        for link in loads {
            guard let store = linkAllowed(link.url, kind: .visible, in: webView, of: tab) else { continue }
            if let existing = page(for: link.url, in: store) {
                if existing.base === tab { existing.lastNeeded = Date() }
                continue
            }
            startLink(link.url, kind: .visible, in: store, from: webView, of: tab)
        }
    }

    /// Starts a link's hidden page; on the page's own origin with its session storage (read
    /// first: a few milliseconds).
    private func startLink(_ url: URL, kind: Kind, in store: TabStore, from webView: WKWebView, of tab: Tab) {
        let referrer = Self.referrer(for: url, from: webView.url)
        let start = { [weak self, weak webView, weak tab, weak store] (storage: String?) in
            guard let self, let webView, let tab, let store, Predict.allowed, tab.webView === webView, self.page(for: url, in: store) == nil,
                  kind != .press || self.cancelledPress.map({ !Self.sameTarget($0, url) }) ?? true,
                  self.startPage(url, kind: kind, isSearch: Self.isSearchResults(url), in: store, base: tab, source: webView,
                                 referrer: referrer, sessionStorage: storage),
                  let page = self.page(for: url, in: store) else { return }
            if kind == .press { page.pressed = Date() }
        }
        guard referrer != nil, let origin = Self.origin(url) else { start(nil); return }
        // Only the storage of the link's own origin.
        let read = "location.origin === \(Self.jsString(origin)) ? JSON.stringify(Object.entries(sessionStorage)) : null"
        webView.evaluateJavaScript(read, in: nil, in: FeatureWorld.world) { result in
            MainActor.assumeIsolated {
                let storage = (try? result.get()) as? String
                start(storage.flatMap { $0 == "[]" || $0.utf8.count > 512 * 1024 ? nil : $0 })
            }
        }
    }

    /// The page script: `url`'s link in `webView`'s page is no longer on screen.
    func linkOffScreen(_ url: URL, in webView: WKWebView) {
        drop(where: { $0.kind.isLink && $0.kind != .press && $0.source === webView && Self.sameTarget($0.url, url) }, .offScreen)
    }

    /// `tab`'s page navigates by itself (a tap that adopted nothing, a script, Back): the pages
    /// loaded for its links can no longer be opened from it. Another fragment is no navigation.
    /// (The Mac keeps a pressed link for a new tab; on iOS a press never opens one: `target`
    /// links are not loaded.)
    func tabNavigates(_ tab: Tab, to url: URL) {
        if let here = tab.webView?.url, Self.withoutFragment(here) == Self.withoutFragment(url) { return }
        drop(where: { $0.kind.isLink && $0.base === tab }, .stale)
    }

    /// The links `webView`'s page script should report leaving the screen.
    func watchedLinks(in webView: WKWebView) -> [(url: URL, kind: Kind)] {
        pages.filter { $0.kind.isLink && $0.source === webView }.map { ($0.url, $0.kind) }
    }

    // MARK: New tab page

    /// A new tab page is on screen in `store`'s window: what the user usually opens from one at
    /// this time of day loads hidden (NewTabPredictor).
    static func newTabShown(_ tab: Tab, in store: TabStore) {
        guard Predict.mode.preloads, Predict.allowed, !Predict.networkExpensive, mayPredict(in: store), !tab.isPrivate,
              tab.isBlank, !tab.hasWebView, store.selected === tab else { return }
        NewTabPredictor.shared.predict { url, _ in
            guard let url, Predict.mode.preloads, Predict.allowed, !Predict.networkExpensive, mayPredict(in: store),
                  store.selected === tab, tab.isBlank, !tab.hasWebView, isSafeToPreload(url) else { return }
            let preloader = Preloader.shared
            if let existing = preloader.page(for: url, in: store) { existing.lastNeeded = Date(); return }
            preloader.startPage(url, kind: .newTab, isSearch: false, in: store, base: nil)
        }
    }

    // MARK: Sweep

    /// Pages that hold only while something is on screen (links, a new tab page's guess) are
    /// checked twice a second while there are any.
    private var sweepTimer: Timer?

    private func startSweeping() {
        guard sweepTimer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.sweep() } }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        sweepTimer = timer
    }

    /// Drops what can no longer be opened: a link whose page is not on screen any more (another
    /// tab, the window gone) or navigated; a new tab page's guess once that page is gone.
    func sweep() {
        for page in pages {
            switch page.kind {
            case .hover, .press, .result, .next, .visible:
                guard let base = page.base, let view = base.webView, base.store?.selected === base else { dropPage(page, .offScreen); continue }
                if page.baseItem != nil, view.backForwardList.currentItem !== page.baseItem {
                    dropPage(page, .stale)
                } else if page.kind != .press, view.window == nil {
                    dropPage(page, .offScreen)
                }
            case .newTab:
                guard let store = page.store, let tab = store.selected, tab.isBlank, !tab.hasWebView,
                      BrowserViewController.forStore(store)?.viewIfLoaded?.window != nil else { dropPage(page, .offScreen); continue }
            case .bar:
                break
            }
        }
        if !pages.contains(where: { $0.kind.isLink || $0.kind == .newTab }) {
            sweepTimer?.invalidate()
            sweepTimer = nil
        }
    }

    // MARK: Hooks (TabWebDelegate, Tab, TabLifecycle)

    static func isHidden(_ tab: Tab) -> Bool { instance?.pages.contains { $0.host === tab } ?? false }
    static func isHidden(_ webView: WKWebView) -> Bool { instance?.pages.contains { $0.host.webView === webView } ?? false }

    /// TabWebDelegate: the hidden page asked for something that would reach the user. Drops it
    /// and returns true when `tab` is a hidden page's tab.
    static func cancels(_ tab: Tab, _ reason: DropReason) -> Bool {
        guard let instance, let page = instance.pages.first(where: { $0.host === tab }) else { return false }
        instance.dropPage(page, reason)
        return true
    }

    /// TabWebDelegate's commit / finish: a hidden page's are held back until a tab adopts it
    /// (no history visit, no feature hook for a page nobody opened). True when held back.
    static func holdsBack(_ tab: Tab, finished: Bool) -> Bool {
        guard let page = instance?.pages.first(where: { $0.host === tab }) else { return false }
        if finished { page.finished = true } else { page.committed = true; page.finished = false }
        return true
    }

    /// TabWebDelegate's policy for every navigation action. A hidden page: an external app, a
    /// download or a main-frame URL rule 4 would not allow drops it (true: cancel). A tab on
    /// screen: a tap on a link whose page loaded hidden for this tab takes that page over (true:
    /// cancel, the tab shows it now); any other main-frame navigation drops its links' pages.
    static func intercepts(_ action: WKNavigationAction, in tab: Tab) -> Bool {
        guard let instance, let url = action.request.url else { return false }
        if instance.pages.contains(where: { $0.host === tab }) {
            let scheme = url.scheme?.lowercased() ?? ""
            if !["http", "https", "about", "data", "blob"].contains(scheme) { return cancels(tab, .externalApp) }
            if action.shouldPerformDownload { return cancels(tab, .download) }
            if action.targetFrame?.isMainFrame == true, !["about", "data", "blob"].contains(scheme),
               sendsSomething(action) || !isSafeNavigation(url, ofHidden: tab) {
                return cancels(tab, .unsafe)
            }
            return false
        }
        guard action.targetFrame?.isMainFrame == true else { return false }
        let tapped = action.navigationType == .linkActivated
            || (action.navigationType == .other && instance.wasJustPressed(url, in: tab))
        if tapped, (action.request.httpMethod ?? "GET").uppercased() == "GET", let store = tab.store,
           let page = instance.page(for: url, in: store), page.kind.isLink, page.base === tab,
           instance.adopt(page, into: tab) {
            return true
        }
        if action.navigationType != .reload { instance.tabNavigates(tab, to: url) }
        return false
    }

    /// A script navigates `tab`'s page to `url` a moment after the user pressed that very link.
    private func wasJustPressed(_ url: URL, in tab: Tab) -> Bool {
        guard lastPressTab === tab, let store = tab.store, let page = page(for: url, in: store), page.base === tab,
              let pressed = page.pressed else { return false }
        return Date().timeIntervalSince(pressed) <= timings.pressWindow
    }

    /// TabWebDelegate's response policy: a hidden page's response that would be a download drops it.
    static func interceptsDownload(_ response: WKNavigationResponse, in tab: Tab) -> Bool {
        guard isHidden(tab) else { return false }
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        guard !response.canShowMIMEType || disposition.lowercased().hasPrefix("attachment") else { return false }
        return cancels(tab, .download)
    }

    /// TabWebDelegate's authentication: a hidden page asking for a sign-in (HTTP auth, a client
    /// certificate) is dropped; a server's certificate is checked as usual.
    static func challenge(_ challenge: URLAuthenticationChallenge, in tab: Tab) -> (URLSession.AuthChallengeDisposition, URLCredential?)? {
        guard isHidden(tab) else { return nil }
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust { return (.performDefaultHandling, nil) }
        _ = cancels(tab, .signIn)
        return (.cancelAuthenticationChallenge, nil)
    }

    /// TabWebDelegate: a hidden page's load failed (stopped by the blocker, no connection, an
    /// error page would follow): it goes. A load replaced by another (a redirect by script, a
    /// cleaned address) is no failure. True when `tab` is a hidden page's tab.
    static func failed(_ tab: Tab, _ error: Error) -> Bool {
        guard isHidden(tab) else { return false }
        let error = error as NSError
        let replaced = (error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled)
            || (error.domain == "WebKitErrorDomain" && error.code == 102)
        if !replaced { _ = cancels(tab, .failed) }
        return true
    }

    /// TabLifecycle's memory warning (rule 9).
    static func memoryPressure() {
        instance?.dropAll(.memoryPressure)
        Predict.noteMemoryPressure()
    }

    // MARK: Adoption

    /// Tab.load: the tab is asked to load `url` (typed, a row of the list, the new tab page). A
    /// hidden page of that URL in its window is taken over instead; true when it was.
    static func adopt(_ url: URL, into tab: Tab) -> Bool {
        guard let store = tab.store, !tab.isPrivate, Predict.mode.preloads else { return false }
        if tab.isBlank, !tab.hasWebView { NewTabPredictor.shared.record(url) }
        guard let instance, let page = instance.page(for: url, in: store) else { return false }
        return instance.adopt(page, into: tab)
    }

    /// Case (1): `tab` has no web view: it takes the hidden one. Case (2): it shows a page: only
    /// the tab whose list the page carries, unchanged since, not in fullscreen and not typed
    /// into; otherwise the page goes (the tab loads the URL itself).
    private func adopt(_ page: Page, into tab: Tab) -> Bool {
        guard let hidden = page.host.webView else { return false }
        // A load that ended without a page (stopped by the blocker, failed): the tab loads it itself.
        guard hidden.isLoading || page.committed else {
            dropPage(page, .failed)
            return false
        }
        if let current = tab.webView {
            guard page.base === tab, page.baseWebView === current, let item = page.baseItem,
                  current.backForwardList.currentItem === item, current.fullscreenState == .notInFullscreen,
                  !Self.isEdited(current) else {
                if !page.kind.isLink || page.base === tab { dropPage(page, .stale) }
                return false
            }
        }
        pages.removeAll { $0 === page }
        lastDrop = .adopted
        page.expiry?.cancel()
        page.fullscreen = nil
        if page.kind.isLink { LinkPreload.watch(page.source) }
        let preferences = hidden.configuration.preferences
        preferences.javaScriptCanOpenWindowsAutomatically = !Preferences.shared.blockPopups
        preferences.inactiveSchedulingPolicy = .suspend
        // The session storage carried over was for the page's first document only.
        if let script = page.sessionScript {
            let contents = hidden.configuration.userContentController
            let others = contents.userScripts.filter { $0 !== script }
            contents.removeAllUserScripts()
            for other in others { contents.addUserScript(other) }
        }
        let painted = PageCover.hasPainted(hidden)
        let previous = tab.takeOver(hidden, url: page.loadURL)
        WebKitPrivate.setPageMuted(hidden, false)
        hidden.setAllMediaPlaybackSuspended(false)
        tab.blockedCount = WebEngine.shared.blocker.blockedCount(for: hidden)
        // A list carried for the tab on screen, but opened in a tab without a page: only the page stays.
        if previous == nil, page.base != nil, page.committed { WebKitPrivate.clearBackForwardList(hidden) }
        // What the hidden page held back happens now: the commit's hooks, and once loaded the
        // visit (history), icon and the rest of didFinish's.
        if page.committed {
            tab.didCommit()
            WebHooks.shared.didCommit.forEach { $0(tab) }
            if page.finished, !hidden.isLoading {
                tab.didFinish()
                WebHooks.shared.didFinish.forEach { $0(tab) }
            }
        }
        if let url = hidden.url, url.scheme == "http", let host = url.host?.lowercased() { visitedHTTPHosts.insert(host) }
        PasswordManager.shared.webViewDidAdopt(hidden)
        if let previous { cover(tab, with: previous, painted: painted) }
        Predict.count(.pagesUsed)
        Predict.count(kind: page.kind.rawValue, used: true)
        // A page opened: the other typing guesses of that window were wrong.
        if page.kind.isTyping, let store = page.store { committed(in: store) }
        Task { @MainActor in withExtendedLifetime(page) {} }
        return true
    }

    /// Case (2) before the hidden page painted: the page the tab showed stays on top (inert)
    /// until the new one paints or finishes, at most 3 s, as WebKit does within one web view.
    private func cover(_ tab: Tab, with previous: KiteWebView, painted: Bool) {
        previous.stopLoading()
        guard !painted, let store = tab.store, let browser = BrowserViewController.forStore(store), store.selected === tab else { return }
        previous.isUserInteractionEnabled = false
        previous.frame = browser.pageContainer.bounds
        browser.pageContainer.addSubview(previous)
        covers[ObjectIdentifier(tab)] = previous
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak tab] in
            MainActor.assumeIsolated { if let tab { self?.uncover(tab) } }
        }
    }

    private var covers: [ObjectIdentifier: KiteWebView] = [:]

    private func uncover(_ tab: Tab) {
        covers.removeValue(forKey: ObjectIdentifier(tab))?.removeFromSuperview()
    }

    // MARK: Everything

    func dropAll() { dropAll(.requested) }

    private func dropAll(_ reason: DropReason) {
        lookingUp = nil
        lastTyping = nil
        laterGuesses?.cancel()
        laterGuesses = nil
        for page in pages { dropPage(page, reason) }
    }

    #if DEBUG
    /// Tests: forget the rate limit's history and the link state of earlier tests.
    func resetForTesting() {
        dropAll(.requested)
        starts.removeAll()
        selfNavigatingOrigins.removeAll()
        editedDocuments.removeAllObjects()
        hovered.removeAll()
        timings = Timings()
        lastDrop = nil
    }

    /// Tests: true for a URL whose hidden page is made but never requested.
    static var skipLoadForTesting: ((URL) -> Bool)?

    /// Tests: an http host the history lookup would find (the loopback server's).
    func allowHTTPForTesting(_ host: String) { visitedHTTPHosts.insert(host.lowercased()) }

    /// Tests: the hidden page loaded for `url`, if any.
    func pageForTesting(_ url: URL) -> Page? { pages.first { Self.sameTarget($0.url, url) } }
    #endif
}
