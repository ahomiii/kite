import AppKit
import WebKit
import BlockerKit

/// The preload engine of predictive preloading (docs/predictive-preload.md): loads the pages
/// the user is about to open in hidden web views, which a tab then takes over, and wakes
/// the sleeping tabs the pointer is heading to. The predictors and the page script decide
/// *what*; this file decides whether it is allowed and does it. Every rule of the spec is
/// enforced here, so no caller can get it wrong: `Predict.allowed` at every entry, never
/// private or agents' windows and tabs, `isSafeToPreload`, the budget (`timings.budget`
/// hidden pages and woken tabs together in the whole app), one rate limit for every kind
/// of load, drops on memory pressure and in Efficiency.
///
/// What loads hidden (`Kind`):
/// - `.bar`: the first three eligible guesses can load. Up to five can warm a connection.
///   Reconcile on each list change, keeping only guesses that still qualify.
/// - `.newTab`: a new tab page was shown; `newTabShown` loads what the user usually opens from one.
/// - `.hover`: the pointer rests on a link (`hoverLink`); `.press`: the mouse button went down on
///   one (`pressLink`, from the page script); the click a moment later adopts it.
/// - `.result` / `.next`: the first result of a search results page, a page's "next page" link,
///   once on screen in the selected tab (`linkCandidate`, from the page script).
///
/// Lifetimes (`Timings`): a page stays while its reason holds (the bar is open with it in its
/// list, the pointer is on the link, the link is on screen). Superseded guesses go
/// immediately. A pressed link has three seconds to be opened. Unused loads expire
/// after 60 seconds. When full, the allocator ranks by expected head start.
///
/// Adoption happens by itself when a tab of that window is asked to load a URL a hidden page
/// was started with (`Tab.load`, `Tab.makeWebView`; `sameTarget`), whatever the entry point
/// (address bar, command bar, new tab, ⌘-click), and when a link click in the tab whose list
/// the page carries navigates there (TabWebDelegate's policy: `Tab.adoptPreloadedLink`).
///
/// A hidden page is a real `Tab` with no owner, so the very `TabWebDelegate` policy path,
/// ad-blocker setup and site settings of a tab load apply to it; it is in no window's tab
/// list, so it is in no tab strip, session, history, task manager or `list_tabs`. Its UI
/// delegate is `PreloaderGuard` instead: anything that would reach the user (dialog,
/// permission or sign-in prompt, passkey, window.open, print, fullscreen, picture in picture)
/// drops the page, as do a download, an external-app URL and a failed load (TabWebDelegate's
/// hooks). It is muted and loads at the window's page size, so it lays out once.
///
/// Two kinds of adoption. (1) The tab has no web view yet (new tab page, a new tab): it
/// simply takes the hidden one. (2) The tab shows a page (typing in a live tab's bar, a link
/// in its page): the hidden web view was given that tab's back/forward list before loading
/// (WebKit SPI, see `WebKitPrivate.carryBackForwardList`), so the page is the entry after the
/// current one and the forward list goes, as with a load of its own; adopted only if the tab
/// did not navigate since. The page the tab showed is kept for a while (`Tab.Parked`), so Back
/// to it is instant instead of a reload.
///
/// Measured (PreloadSelfTest, loopback fixture with 150 ms server latency, median of 3):
/// typed URL opened → page presentable 184 ms without the hidden load (spare web view
/// ready), 12 ms with it. A hidden web view that was never in a window loads to the end
/// despite `inactiveSchedulingPolicy = .suspend`, and its timers run; its first layout happens
/// hidden, so the tab shows it at the next frame. WebKit holds a hidden page's location
/// request (like camera and microphone) until the page is visible: it asks only once adopted.
@MainActor
final class Preloader {
    /// Made by the first prediction: Efficiency mode never creates one, and the hooks in
    /// Tab/TabWebDelegate/TabLifecycle cost a nil check then.
    private(set) static var instance: Preloader?
    static var shared: Preloader {
        if let instance { return instance }
        let made = Preloader()
        instance = made
        return made
    }

    /// Lifetimes and limits (docs: "Lifetimes"); self-tests shorten them.
    struct Timings {
        /// Release unused address-bar and link pages on the next run loop turn.
        var pageGrace: TimeInterval = 0
        /// A woken tab after the pointer left it or the prediction moved on: bridges the gaps
        /// between a prediction, the hover and the mouse-down.
        var tabGrace: TimeInterval = 0.45
        /// A typing page after the bar opened something: adoption happens at once (in the same
        /// event), so a page still here a moment later was the wrong guess (was 1 s).
        var commitGrace: TimeInterval = 0
        /// A pressed link that was not clicked (dragged away, or the page handled the click itself).
        var pressGrace: TimeInterval = 3
        /// Expire unused loads unless still hovered or selected in tab search.
        var maxUnused: TimeInterval = 60
        /// Hidden pages and woken tabs alive at once (6 on a Mac with 24 GB of memory or more,
        /// 4 with 16 GB, 2 below), of which at most `maxWoken` woken tabs.
        var budget = Timings.memoryBudget
        var maxWoken = 2
        /// Every hidden load and tab wake counts: at most `rateLimit` per minute (a pressed
        /// link is exempt: the click is on its way), of them at most `searchLimit` search results
        /// pages (an engine answers too many searches with a CAPTCHA) and `siteLimit` per site
        /// (a site's bot protection would challenge the user's own visits). No overall limit
        /// since Dec 11 (the owner's rule; it was 60 a minute).
        var rateLimit = Int.max
        var searchLimit = 20
        var siteLimit = 12
        /// A link pressed this recently may be taken over by a script's navigation to it (a page
        /// whose click handler navigates itself).
        var pressWindow: TimeInterval = 1.5

        static let memoryBudget: Int = {
            let gigabytes = ProcessInfo.processInfo.physicalMemory >> 30
            return gigabytes >= 24 ? 6 : gigabytes >= 16 ? 4 : 2
        }()
    }
    var timings = Timings()

    private init() {
        if let saved = UserDefaults.standard.stringArray(forKey: Self.spaOriginsKey) {
            selfNavigatingOrigins = Set(saved)
        }
        Predict.onModeChange { [weak self] mode in if !mode.preloads { self?.dropAll(.mode) } }
        Predict.onForget { [weak self] in
            self?.visitedHTTPHosts.removeAll()
            self?.selfNavigatingOrigins.removeAll()
            UserDefaults.standard.removeObject(forKey: Self.spaOriginsKey)
            self?.dropAll(.forget)
        }
    }

    /// Why a hidden page was dropped (self-tests read `lastDrop`).
    enum DropReason: String {
        case replaced, requested, unused, mode, forget, memoryPressure, stale, adopted
        case dialog, permission, signIn, passkey, window, print, fullscreen, pictureInPicture
        case download, externalApp, failed, closed
        /// `Predict.allowed` turned false (a metered network, Low Power Mode, a hot Mac).
        case disallowed
        /// The hidden page went somewhere rule 4 would not have let it start (a redirect, a script).
        case unsafe
        /// A stronger prediction needed this slot.
        case evicted
        /// Its link is no longer on screen (scrolled away, another tab selected, window hidden).
        case offScreen
        /// The tab opened the very page itself: Kite didn't hand it over in time, or couldn't. The guess was right, so
        /// it counts neither against the guess nor as "this site handles its own clicks" (SlotStats.handlesClicks).
        case navigated
    }
    private(set) var lastDrop: DropReason?

    /// What a hidden page was loaded for.
    enum Kind: String {
        case bar, newTab, hover, press, result, next
        /// Loaded for a link in a page (the page's tab carries it).
        var isLink: Bool { self == .hover || self == .press || self == .result || self == .next }
        /// Loaded for the address bar or command bar of its window.
        var isTyping: Bool { self == .bar || self == .newTab }
    }

    // MARK: Rules

    /// Rules 2 and 3: never in private windows, never in agents' windows (headless agent
    /// runs are already off through `Predict.allowed`).
    private static func mayPredict(in model: BrowserModel) -> Bool {
        guard !model.isPrivate, !AgentHeadless.isAgentModel(model) else { return false }
        return !AgentHeadless.isHiddenWindow(controller(of: model)?.window)
    }

    private static func controller(of model: BrowserModel) -> BrowserWindowController? {
        (NSApp.delegate as? AppDelegate)?.windows.first { $0.model === model }
    }

    /// Rule 4: https always; http only to a host in the user's history; never kite://,
    /// file:, data:, javascript: or anything else; never a URL whose path or query has a
    /// word that changes something (log out, delete, pay…), as a whole word, also inside
    /// camelCase or with -/_ ("sign-out", "deleteAccount", "log_out").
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
        "switch", "switchprofile", "profile", "oauth", "sso", "callback", "authorize", "revoke", "verify", "activate",
        "deactivate", "reset", "tkn", "token", "csrf", "nonce",
    ]

    static func changesSomething(_ url: URL) -> Bool {
        var text = url.path
        if var query = url.query {
            if query.utf8.contains(UInt8(ascii: "+")) { query = query.replacingOccurrences(of: "+", with: " ") }
            if query.utf8.contains(UInt8(ascii: "%")) { query = query.removingPercentEncoding ?? query }
            text += " " + query
        }
        if let answer = text.utf8.withContiguousStorageIfAvailable(asciiChangesSomething) ?? nil { return answer }
        let words = Self.words(text)
        if words.contains(where: stateChangingWords.contains) { return true }
        // "sign out", "log-off", "logOut": the two words apart.
        for (word, next) in zip(words, words.dropFirst()) where (next == "out" || next == "off") && (word == "sign" || word == "log") { return true }
        return false
    }

    /// `stateChangingWords` as `asciiChangesSomething` packs a word: its bytes, at most 16.
    private static let packedStateChangingWords: Set<SIMD2<UInt64>>? = {
        guard stateChangingWords.allSatisfy({ $0.utf8.count <= 16 }) else { return nil }
        return Set(stateChangingWords.map { word in
            word.utf8.enumerated().reduce(into: SIMD2<UInt64>()) { packed, byte in
                let lane = byte.offset >> 3
                packed[lane] = packed[lane] << 8 | UInt64(byte.element)
            }
        })
    }()

    /// `changesSomething` for plain ASCII, read in place (the words are those of `words`); nil for
    /// any other text. The pointer predictor asks this about sleeping tabs at every mouse move.
    private static func asciiChangesSomething(_ text: UnsafeBufferPointer<UInt8>) -> Bool? {
        let letters = { (word: StaticString) in word.withUTF8Buffer { $0.reduce(UInt64(0)) { $0 << 8 | UInt64($1) } } }
        let sign = letters("sign"), log = letters("log"), out = letters("out"), off = letters("off")
        guard let packedStateChangingWords, text.allSatisfy({ $0 < 0x80 }) else { return nil }
        var word = SIMD2<UInt64>(), length = 0
        var previousLower = false, afterSignOrLog = false
        func endsInMatch() -> Bool {
            guard length > 0 else { return false }
            defer { word = SIMD2(); length = 0 }
            if length <= 16, packedStateChangingWords.contains(word) { return true }
            let short = length <= 8 ? word[0] : 0
            if afterSignOrLog, short == out || short == off { return true }
            afterSignOrLog = short == sign || short == log
            return false
        }
        for byte in text {
            let lower = byte | 0x20
            let isLetter = lower >= 0x61 && lower <= 0x7A
            guard isLetter || (byte >= 0x30 && byte <= 0x39) else {
                if endsInMatch() { return true }
                previousLower = false
                continue
            }
            if isLetter, byte != lower, previousLower, endsInMatch() { return true }
            if length < 16 { word[length >> 3] = word[length >> 3] << 8 | UInt64(isLetter ? lower : byte) }
            length += 1
            previousLower = isLetter && byte == lower
        }
        return endsInMatch()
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

    /// Hosts of http pages known to be in history (lowercased). Filled by a history lookup the
    /// first time an http URL is to load (it loads once the lookup confirms it) and by
    /// adoptions; emptied by `Predict.forget()` (Clear Browsing Data ▸ History).
    private var visitedHTTPHosts: Set<String> = []
    /// The http URL a lookup is running for (a newer one supersedes it).
    private var lookingUp: URL?

    private func lookUpHost(of url: URL, then retry: @escaping @MainActor () -> Void) {
        guard let host = url.host?.lowercased(), lookingUp?.absoluteString != url.absoluteString else { return }
        lookingUp = url
        // Every stored URL has a path ("/" at least), so "//host/" and "//host:port/" find the host
        // through LIKE; the rows are then compared exactly (a title could contain it too).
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

    /// The page area of `model`'s window (a hidden page lays out once, at the size it is shown at).
    private static func pageSize(in model: BrowserModel) -> NSSize {
        if let size = controller(of: model)?.webContainer.bounds.size, size.width > 0, size.height > 0 { return size }
        if let size = model.selectedTab?.webView?.bounds.size, size.width > 0, size.height > 0 { return size }
        return NSSize(width: 1280, height: 800)
    }

    // MARK: Pages

    /// A hidden page: its tab (no owner), what it was asked to load and why, and in case (2)
    /// the live tab whose back/forward list it carries.
    @MainActor final class Page {
        /// The URL as requested (adoption compares it with `sameTarget`; redirects don't matter).
        let url: URL
        var kind: Kind
        let isSearch: Bool
        weak var model: BrowserModel?
        let host: Tab
        /// Case (2): the tab whose page the load started from (the selected tab for typing, the
        /// link's tab for links), its web view and that list's current item. The hidden web view
        /// got that list first, so the page is the entry after it: Back from the adopted page goes there.
        weak var base: Tab?
        weak var baseWebView: WKWebView?
        weak var baseItem: WKBackForwardListItem?
        /// The hidden web view's copy of `baseItem` (its own list's item, carried): Back from the
        /// adopted page goes to it (`Tab.adoptPreloadedPage` keeps the previous page for that).
        weak var carriedItem: WKBackForwardListItem?
        /// Links: the page that shows the link (its script reports whether it is still on screen).
        weak var source: WKWebView?
        /// When the mouse button went down on its link (`.press`).
        var pressed: Date?
        /// When its reason last held (the budget makes room by this).
        var lastNeeded = Date()
        /// SlotAllocator: its request id, kind and the source net's probability of use.
        var slotID = 0
        var slotKind: SlotKind = .bar
        var probability: Float?
        let startedAwake = Tab.awakeNow()
        var expiry: DispatchWorkItem?
        var expiresAt = Date.distantFuture
        var uiGuard: PreloaderGuard?
        var fullscreen: NSKeyValueObservation?

        init(url: URL, kind: Kind, isSearch: Bool, model: BrowserModel, host: Tab) {
            self.url = url
            self.kind = kind
            self.isSearch = isSearch
            self.model = model
            self.host = host
        }
    }

    /// The hidden pages, oldest first.
    private(set) var pages: [Page] = []
    /// The newest hidden page (self-tests).
    var page: Page? { pages.last }

    private static func site(_ url: URL?) -> String {
        let host = (url?.host ?? "").lowercased()
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private func page(for url: URL, in model: BrowserModel) -> Page? {
        pages.first { $0.model === model && Self.sameTarget($0.url, url) && $0.host.isLive }
    }

    /// Typing (address bar, command bar): `urls` best first (up to 5); `load[i]` true for the
    /// ones to load hidden (the predictor marks up to 3), `searches[i]` for search results pages.
    /// This window's typing pages that are not in `urls` go at once.
    func preloadPages(_ urls: [URL], in model: BrowserModel, load: [Bool], searches: [Bool] = [], probabilities: [Float] = []) {
        guard Predict.allowed, Self.mayPredict(in: model), !urls.isEmpty else {
            drop(where: { $0.kind.isTyping && $0.model === model }, .replaced)
            return
        }
        lastTyping = TypingCall(urls: urls, load: load, searches: searches, probabilities: probabilities, model: model)
        let scores: [Float?] = urls.indices.map { $0 < probabilities.count ? probabilities[$0] : nil }
        let tiers = scores.map { $0.map(PreloadTier.init) ?? .immediate }
        drop(where: { page in
            guard page.kind.isTyping && page.model === model else { return false }
            guard let i = urls.firstIndex(where: { Self.sameTarget($0, page.url) }) else { return true }
            return tiers[i] < .available || i >= load.count || !load[i]
        }, .replaced)
        let base = Self.base(in: model)
        var searchLoaded = pages.contains { $0.kind.isTyping && $0.model === model && $0.isSearch }
        for (index, url) in urls.prefix(5).enumerated() {
            let isSearch = (index < searches.count && searches[index]) || Self.isSearchResults(url)
            let tier = tiers[index]
            guard tier != .ignore else { PreloadMetrics.skip(.bar, "confidence"); continue }
            guard index < load.count, load[index], tier >= .available else {
                PreloadMetrics.skip(.bar, tier == .connect ? "connection" : "rank")
                Preconnect.hint(url, in: model)
                continue
            }
            if let existing = page(for: url, in: model) {
                // Still a guess: it stays (a link page of that URL becomes a typing page: the bar will open it).
                if existing.kind.isLink, existing.base !== base { dropPage(existing, .replaced) } else {
                    if existing.kind != .press { existing.kind = .bar }
                    touch(existing, for: timings.maxUnused)
                    if existing.kind == .bar { existing.probability = scores[index] }
                    continue
                }
            }
            if isSearch && searchLoaded { PreloadMetrics.skip(.bar, "searchAlreadyLoaded"); continue }
            guard Self.isSafeToPreload(url) else {
                PreloadMetrics.skip(.bar, "unsafe")
                Preconnect.hint(url, in: model)
                if url.scheme?.lowercased() == "http", !Self.changesSomething(url), url.host?.isEmpty == false {
                    lookUpHost(of: url) { [weak self, weak model] in
                        guard let self, let model, let last = self.lastTyping, last.model === model else { return }
                        self.preloadPages(last.urls, in: model, load: last.load, searches: last.searches, probabilities: last.probabilities)
                    }
                }
                continue
            }
            if startPage(url, kind: .bar, isSearch: isSearch, in: model, base: base, probability: scores[index]) {
                if isSearch { searchLoaded = true }
            } else { Preconnect.hint(url, in: model) }
        }
    }

    private struct TypingCall {
        let urls: [URL]
        let load: [Bool]
        let searches: [Bool]
        let probabilities: [Float]
        weak var model: BrowserModel?
    }

    /// The single-guess form the earlier engine had: #1 loads when `loadFirst`, #2 and #3 get a connection.
    func preloadPages(_ urls: [URL], in model: BrowserModel, loadFirst: Bool, isSearch: Bool) {
        preloadPages(urls, in: model, load: [loadFirst], searches: [isSearch])
    }

    /// The last typing call (an http host lookup that succeeds repeats it).
    private var lastTyping: TypingCall?

    /// Is `url` a search engine's results page? Kite's engines and search keywords by host and
    /// path, with a query; no guess from the name (any site can say "search": such a page would
    /// make links to other sites load hidden, `hoverLoads`).
    static func isSearchResults(_ url: URL) -> Bool {
        guard url.query?.isEmpty == false else { return false }
        let host = url.host?.lowercased()
        return searchResultsPages.contains { $0.host == host && $0.path == url.path }
    }

    private static let searchResultsPages: [(host: String?, path: String)] = {
        let pages = SearchEngine.allCases.map { $0.searchURL("kite") } + SearchKeywords.engines.compactMap { URL(string: $0.template.replacingOccurrences(of: "%s", with: "kite")) }
        return pages.filter { $0.query != nil }.map { ($0.host, $0.path) }
    }()

    /// May the hidden page of `tab` go on to `url` (a redirect, a script)? Rule 4 as for its
    /// first URL; plain http also on the host the page was asked for (with or without "www."):
    /// a site that hops through its own http address is not "a host never visited".
    ///
    /// A page loaded for a link stays on the link's site: a server that redirects a hovered link to another
    /// site (an affiliate "/go/deal", a click counter) would set that site's cookies and count a click nobody
    /// made. Chrome cancels a page-link prerender the same way (`kCrossSiteRedirectInInitialNavigation`).
    /// What the user typed may redirect anywhere, as when they open it.
    static func isSafeNavigation(_ url: URL, ofHidden tab: Tab) -> Bool {
        let page = instance?.pages.first(where: { $0.host === tab })
        if let page, isResultRedirect(page.url) {
            // Google's own hop to the result: from there on the page stays on the result's site.
            if sameTarget(url, page.url) { return true }
            if let here = tab.committedURL, !sameSite(here, page.url), !sameSite(url, here) { return false }
        } else if let page, page.kind.isLink, !sameSite(url, page.url) { return false }
        if isSafeToPreload(url) { return true }
        guard url.scheme?.lowercased() == "http", !changesSomething(url), let page else { return false }
        func bare(_ host: String?) -> String {
            let host = (host ?? "").lowercased()
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        return !bare(url.host).isEmpty && bare(url.host) == bare(page.url.host)
    }

    private static func sameSite(_ a: URL, _ b: URL) -> Bool {
        guard let a = a.host, let b = b.host, !a.isEmpty, !b.isEmpty else { return false }
        return SiteIdentity.registrableDomain(a) == SiteIdentity.registrableDomain(b)
    }

    /// A hidden page never sends a form or anything but a GET (a page that submits itself: a sign-in hand-over,
    /// a consent step): that is the page acting for a user who is not there. Chrome: `kFormSubmitWhenPrerendering`.
    static func sendsSomething(_ action: WKNavigationAction) -> Bool {
        if action.navigationType == .formSubmitted || action.navigationType == .formResubmitted { return true }
        return (action.request.httpMethod ?? "GET").uppercased() != "GET"
    }

    func typingEnded(in model: BrowserModel) {
        lookingUp = nil
        for page in pages where page.kind.isTyping && page.model === model { schedule(page, after: timings.pageGrace) }
    }

    /// The bar is about to open what the user picked. The tab that opens it adopts the hidden
    /// page right away if it is one of them; the others are never used: they go after
    /// `commitGrace`, not after the grace a closed bar gives them (the user may open the bar again).
    func committed(in model: BrowserModel) {
        lookingUp = nil
        for page in pages where page.kind.isTyping && page.model === model {
            schedule(page, after: min(timings.commitGrace, max(0, page.expiresAt.timeIntervalSinceNow)))   // never longer
        }
    }

    /// `Predict.allowed` turned false while something was loaded ahead of time (a metered
    /// network, Low Power Mode, a hot Mac): it goes now, not when its time is up.
    static func disallowed() {
        instance?.dropAll(.disallowed)
    }

    /// The same page for a load: `absoluteString`, or the same once scheme and host are
    /// lowercased, an empty path is "/" and a default port is left out ("https://Example.com"
    /// and "https://example.com/" are one request). Query and fragment must match exactly.
    static func sameTarget(_ a: URL, _ b: URL) -> Bool {
        if a.absoluteString == b.absoluteString { return true }
        if a.baseURL == nil, b.baseURL == nil, differAfterHost(a.absoluteString, b.absoluteString) { return false }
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

    /// True when two web addresses certainly have another path, query or fragment, where
    /// `sameTarget` ignores nothing: most pairs it is asked about, told apart without parsing.
    /// False says nothing: an address with anything a parser could rewrite is left to the parser.
    private static func differAfterHost(_ a: String, _ b: String) -> Bool {
        /// Where the path starts, if it has one and everything from there on is valid as it stands.
        func pathStart(_ text: UnsafeBufferPointer<UInt8>) -> Int? {
            let scheme = text.starts(with: "https://".utf8) ? 8 : text.starts(with: "http://".utf8) ? 7 : 0
            guard scheme > 0, let start = text[scheme...].firstIndex(where: { $0 == 0x2F || $0 == 0x3F || $0 == 0x23 }),
                  text[start] == 0x2F else { return nil }
            func isHex(_ i: Int) -> Bool { i < text.count && isxdigit(Int32(text[i])) != 0 }
            var inFragment = false
            for i in start..<text.count {
                switch text[i] {
                case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x26...0x2F, 0x3A, 0x3B, 0x3D, 0x3F, 0x40, 0x21, 0x24, 0x5F, 0x7E:
                    continue   // 0-9 A-Z a-z &'()*+,-./ : ; = ? @ ! $ _ ~
                case 0x25 where isHex(i + 1) && isHex(i + 2): continue
                case 0x23 where !inFragment: inFragment = true
                default: return nil
                }
            }
            return start
        }
        return a.utf8.withContiguousStorageIfAvailable { x in
            b.utf8.withContiguousStorageIfAvailable { y in
                guard let i = pathStart(x), let j = pathStart(y) else { return false }
                return !x[i...].elementsEqual(y[j...])
            } ?? false
        } ?? false
    }

    /// The live tab whose back/forward list a hidden page carries: the selected one, if it
    /// shows a page. A new tab page or a sleeping tab has none (case 1).
    private static func base(in model: BrowserModel) -> Tab? {
        guard let tab = model.selectedTab else { return nil }
        return mayCarry(tab, in: model) ? tab : nil
    }

    private static func mayCarry(_ tab: Tab, in model: BrowserModel) -> Bool {
        tab.webView != nil && tab.agentClient == nil && !model.isAgentTab(tab)
    }

    /// Starts a hidden load of `url` (already checked against rule 4). False when the rate limit
    /// or the budget leaves no room.
    @discardableResult
    private func startPage(_ url: URL, kind: Kind, isSearch: Bool, in model: BrowserModel, base: Tab?,
                           source: WKWebView? = nil, referrer: String? = nil, sessionStorage: String? = nil,
                           probability: Float? = nil) -> Bool {
        // Never spawn background WebContent processes while watching fullscreen video.
        let slotKind = Self.slotKind(kind, predicted: probability != nil && kind == .hover, isSearch: isSearch)
        guard !PageFullscreen.shared.isActive else { PreloadMetrics.skip(slotKind, "fullscreen"); return false }
        let ownLink = kind.isLink && !Self.isResultRedirect(url) && source.map { Self.site($0.url) == Self.site(url) } ?? false
        guard let slotID = claimSlot(url, kind: slotKind, isSearch: isSearch, probability: probability, ownLink: ownLink) else { return false }
        // Not the spare web view: it stays for the guesses that only get a connection, and its
        // about:blank would take a carried back/forward list with it at the first commit
        // (Tab.adoptedSpare). A configuration of its own goes through the opener path, which loads nothing.
        // The engine a tab opening `url` would use (docs/chromium-engine.md, "Preloading and performance").
        let chromium = ChromiumPreload.engine(for: url) == .chromium ? ChromiumPreload.makeHiddenPage(carrying: base?.webView) : nil
        let configuration = chromium?.configuration ?? WebEngine.shared.makeConfiguration(isPrivate: false)
        // So that a script's window.open reaches PreloaderGuard (which drops the page)
        // instead of failing silently; set back at adoption.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let host = chromium.map { Tab(chromiumWebView: $0, isPrivate: false) } ?? Tab(openerConfiguration: configuration, isPrivate: false)
        let page = Page(url: url, kind: kind, isSearch: isSearch, model: model, host: host)
        page.slotID = slotID
        page.slotKind = slotKind
        page.probability = probability
        page.source = source
        pages.append(page)
        if slotKind.isBar { SearchPredictor.preloaded(url, in: model, excluded: false) }
        if slotKind == .predicted, let source { LinkNet.preloaded(url, in: source, excluded: false) }
        // A link's page on the same origin sees the session storage the click would have carried
        // over (sites keep sign-in state there): put in before its first script runs.
        var sessionScript: WKUserScript?
        if let sessionStorage, let origin = Self.origin(url) {
            let source = "(() => { if (location.origin !== \(Self.jsString(origin)) || sessionStorage.length) return;"
                + " try { for (const [k, v] of \(sessionStorage)) sessionStorage.setItem(k, v); } catch (_) {} })();"
            let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
            configuration.userContentController.addUserScript(script)
            sessionScript = script
        }
        let webView = host.makeWebView(size: Self.pageSize(in: model))
        (webView as? KiteWebView)?.initialSessionScript = sessionScript
        WebKitPrivate.setPageMuted(webView, true)
        webView.setAllMediaPlaybackSuspended(true)   // nothing plays until a tab takes it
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
        if let base, let live = base.webView, ChromiumPreload.carries(webView) {
            (page.base, page.baseWebView) = (base, live)   // its history came with it (ChromiumPreload.makeHiddenPage)
        } else if let base, let live = base.webView, !webView.isChromium, !live.isChromium, let item = live.backForwardList.currentItem {
            if WebKitPrivate.carryBackForwardList(from: live, to: webView) {
                page.base = base
                page.baseWebView = live
                page.baseItem = item
                page.carriedItem = webView.backForwardList.currentItem
            } else if webView.backForwardList.currentItem != nil {
                dropPage(page, .stale)   // a list arrived, but not that one: never let it reach a tab
                return false
            }
        }
        host.load(url, referrer: referrer)   // Tab.load: the same blocker setup and navigation state as a typed URL
        schedule(page, after: kind == .press ? timings.pressGrace : timings.maxUnused)
        Predict.count(.pagesPreloaded)
        Predict.count(kind: slotKind.name, used: false)
        if kind.isLink || kind == .newTab { startSweeping() }
        if kind.isLink { LinkPreload.watch(source) }
        return true
    }

    /// Still needed: it stays for `seconds` more (and counts as recently needed for the budget).
    private func touch(_ page: Page, for seconds: TimeInterval) {
        page.lastNeeded = Date()
        schedule(page, after: seconds)
    }

    private func schedule(_ page: Page, after seconds: TimeInterval) {
        page.expiry?.cancel()
        let work = DispatchWorkItem { [weak self, weak page] in
            MainActor.assumeIsolated {
                guard let self, let page, self.pages.contains(where: { $0 === page }) else { return }
                // A pressed link on a slow site: the tab is still loading it by itself.
                self.dropPage(page, page.kind == .press && page.base?.isLoading == true ? .navigated : .unused)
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
        if reason != .forget { PreloadMetrics.dropped(page.slotKind, reason: String(describing: reason), tab: page.host, since: page.startedAwake) }
        if Self.slotReason(reason).censored, reason != .forget {
            if page.slotKind.isBar, let model = page.model { SearchPredictor.preloaded(page.url, in: model, excluded: true) }
            if page.slotKind == .predicted, let source = page.source { LinkNet.preloaded(page.url, in: source, excluded: true) }
        }
        page.host.close()   // stops loading; the web view and its process go
        if page.slotID != 0, reason != .forget { SlotAllocator.shared.dropped(page.slotID, reason: Self.slotReason(reason)) }
        if page.kind.isLink { LinkPreload.watch(page.source) }
        // Most drops happen inside one of the hidden tab's delegate methods: the tab (which
        // owns its TabWebDelegate) and the guard go once WebKit has returned from it.
        Task { @MainActor in withExtendedLifetime(page) {} }
    }

    // MARK: Links

    /// Origins whose pages handle their own links (a same-document navigation to another path,
    /// history.pushState): their links are not loaded ahead of time any more, persisted across runs.
    private static let spaOriginsKey = "predict.spaOrigins"
    private var selfNavigatingOrigins: Set<String> = []

    /// Path segments for ephemeral/media/SPA viewer routes (e.g. Instagram Stories/Reels/Direct,
    /// Netflix browse/watch/SwitchProfile) that break when cold-loaded in a hidden muted WebView
    /// without the live SPA state.
    private static let skipSameOriginSegments: Set<String> = [
        "stories", "reels", "direct", "messages", "notifications", "compose", "switchprofile", "browse", "watch",
    ]

    /// Documents the user typed into (their back/forward items): nothing of theirs is loaded
    /// ahead of time or taken over, so a page's "unsaved changes" prompt and form state stay.
    private let editedDocuments = NSHashTable<WKBackForwardListItem>.weakObjects()

    static func origin(_ url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        return scheme + "://" + host + (url.port.map { ":\($0)" } ?? "")
    }

    static func jsString(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8)
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    /// Tab: a same-document navigation of `tab`'s page (pushState, a fragment) from `previous`.
    /// Any pushState to a different path on the same origin proves the site uses SPA client-side
    /// routing: stop preloading its same-origin links in cold hidden WebViews.
    static func sameDocumentNavigation(_ tab: Tab, from previous: URL?, to url: URL) {
        guard let previous, let origin = origin(url), origin == Self.origin(previous),
              previous.path != url.path else { return }
        let preloader = Preloader.shared
        let inserted = preloader.selfNavigatingOrigins.insert(origin).inserted
        if inserted {
            if preloader.selfNavigatingOrigins.count > 200, let drop = preloader.selfNavigatingOrigins.first {
                preloader.selfNavigatingOrigins.remove(drop)
            }
            if !AppPaths.isOverridden {
                UserDefaults.standard.set(Array(preloader.selfNavigatingOrigins), forKey: Self.spaOriginsKey)
            }
        }
        preloader.drop(where: { $0.kind.isLink && $0.base === tab }, .stale)
    }

    /// The last press on a link (whatever was loaded for it).
    private weak var lastPressTab: Tab?
    private var lastPressDate = Date.distantPast

    /// The page script: the user typed into `webView`'s page.
    func documentEdited(_ webView: WKWebView) {
        if let item = webView.backForwardList.currentItem { editedDocuments.add(item) } else if !ChromiumPreload.documentEdited(webView) { return }
        drop(where: { $0.kind.isLink && $0.baseWebView === webView && $0.kind != .press }, .stale)
    }

    static func isEdited(_ webView: WKWebView) -> Bool {
        if ChromiumPreload.isEdited(webView) { return true }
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
    /// window, the tab on screen and not typed into, a web page that is not this one and no file,
    /// rule 4, and not a site that handles its own links.
    private func linkAllowed(_ url: URL, in webView: WKWebView, of tab: Tab, kind: SlotKind = .hover) -> BrowserModel? {
        guard let model = tab.owner, Self.mayPredict(in: model), tab.webView === webView, !tab.isPrivate,
              Self.mayCarry(tab, in: model), !Self.isHidden(webView) else { return nil }
        func skip(_ reason: String) -> BrowserModel? { PreloadMetrics.skip(kind, reason); return nil }
        guard Predict.allowed else { return skip("conditions") }
        guard webView.window?.isVisible == true, model.selectedTab === tab else { return skip("background") }
        guard !Self.isEdited(webView), !tab.showsFormResult else { return skip("editedOrForm") }
        // A result's redirect carries an opaque token: words in it mean nothing, where it leads is checked on the way.
        let redirect = Self.isResultRedirect(url)
        guard !Self.fileExtensions.contains(url.pathExtension.lowercased()), redirect || Self.isSafeToPreload(url) else { return skip("unsafe") }
        if let here = webView.url, Self.withoutFragment(here) == Self.withoutFragment(url) { return skip("sameDocument") }
        if !redirect, let origin = Self.origin(url), origin == Self.origin(webView.url) {
            if Predict.spaBanEnabled, selfNavigatingOrigins.contains(origin) { return skip("scriptNavigation") }
            let segments = url.pathComponents.map { $0.lowercased() }
            if segments.contains(where: Self.skipSameOriginSegments.contains) { return skip("unsafePath") }
        }
        if PageFullscreen.shared.isActive { return skip("fullscreen") }
        return model
    }

    static func withoutFragment(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        components.fragment = nil
        return components.string ?? url.absoluteString
    }

    /// The Referer a hidden load sends: the page's URL to its own origin (what a click sends by
    /// default), nothing to another one (the page may have asked for no referrer, which the
    /// pointer alone does not tell).
    static func referrer(for url: URL, from page: URL?) -> String? {
        guard let page, let from = page.scheme?.lowercased(), from == "https" || from == "http",
              origin(url) == origin(page) else { return nil }
        return withoutFragment(page)
    }

    /// Hovering loads the page only for links that cannot be an action: on the page's own site
    /// without a query (an article, a section), or a result on a search results page. Any other
    /// link gets its connection opened, and loads when the button goes down on it.
    static func hoverLoads(_ url: URL, from page: URL?) -> Bool {
        guard let page else { return false }
        if isSearchResults(page) { return isResultRedirect(url) && url.host == page.host || site(url) != site(page) && url.query == nil }
        return site(url) == site(page) && url.query == nil
    }

    /// Google's links to its results: "/goto?url=<token>" (seen since December 2026) and "/url?q=…". The owner
    /// wants them loaded ahead like any result (2026-12-21), although Google counts each as a click. Each is a
    /// request to Google, so it counts against `searchLimit` as a search does (CAPTCHAs).
    static func isResultRedirect(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.path == "/goto" || url.path == "/url", let host = url.host?.lowercased(),
              host == googleHost, let query = url.query else { return false }
        return query.split(separator: "&").contains { $0.hasPrefix("url=") || $0.hasPrefix("q=") }
    }

    private static let googleHost = SearchEngine.google.searchURL("kite").host

    /// The hovered link of each page (the pointer is on it: its page stays needed).
    private var hovered: [ObjectIdentifier: URL] = [:]
    private let predictions = NSMapTable<WKWebView, NSURL>.weakToStrongObjects()

    /// The pointer rested on `url` (nil: on no link) in `webView`, the page of `tab`. True when
    /// the link loads hidden (or already has); false leaves the caller's connection warm-up.
    /// Where the link net is live, it decides whether a new load starts (`linkNetAdmits`).
    @discardableResult
    func hoverLink(_ url: URL?, in webView: WKWebView, of tab: Tab) -> Bool {
        let key = ObjectIdentifier(webView)
        if let previous = hovered[key], url.map({ !Self.sameTarget($0, previous) }) ?? true {
            hovered[key] = nil
            // The pointer left that link: its page stays for the grace period (or until the link leaves the screen).
            for page in pages where page.kind == .hover && page.source === webView && Self.sameTarget(page.url, previous) {
                schedule(page, after: min(timings.pageGrace, max(0, page.expiresAt.timeIntervalSinceNow)))
            }
        }
        guard let url, Self.hoverLoads(url, from: webView.url), let model = linkAllowed(url, in: webView, of: tab) else { return false }
        hovered[key] = url
        let existing = page(for: url, in: model)
        if let existing, existing.base === tab || existing.base == nil {
            touch(existing, for: existing.kind == .press ? timings.pressGrace : timings.maxUnused)
            return true
        }
        guard Self.linkNetAdmits(url, in: webView) else { return false }
        if let existing { dropPage(existing, .replaced) }
        startLink(url, kind: .hover, in: model, from: webView, of: tab)
        return page(for: url, in: model) != nil
    }

    /// Does the link net let the hover on `url` load its page? Where it is live, only when the link's
    /// probability just before the pointer reached it passes what the net's own predictions need
    /// (`predictedLink`). A link it did not score doesn't pass. Where it is not live, every hover does.
    private static func linkNetAdmits(_ url: URL, in webView: WKWebView) -> Bool {
        switch LinkNet.hoverOpinion(of: url, in: webView) {
        case .notLive: return true
        case .probability(let p) where PreloadTier(p) >= .available: return true
        case .probability: PreloadMetrics.skip(.hover, "linkNet")
        case .unscored: PreloadMetrics.skip(.hover, "linkNetUnscored")
        }
        return false
    }

    /// A predictor expects the user to click `url` in `webView`'s page (the pointer heading for it):
    /// loaded as a hovered link is (the same scope, on-screen watch and grace).
    @discardableResult
    func predictedLink(_ url: URL, probability: Float, in webView: WKWebView, of tab: Tab) -> Bool {
        guard let model = linkAllowed(url, in: webView, of: tab, kind: .predicted) else {
            predictionEnded(in: webView)
            return false
        }
        let tier = PreloadTier(probability)
        guard Self.hoverLoads(url, from: webView.url), tier >= .available else {
            predictionEnded(in: webView)
            let reason = tier == .ignore ? "confidence" : (tier == .connect ? "connection" : "linkScope")
            PreloadMetrics.skip(.predicted, reason)
            if tier == .connect && Self.hoverLoads(url, from: webView.url) { Preconnect.hint(url, webView: webView) }
            return false
        }
        predictionEnded(in: webView, keeping: url)
        if let existing = page(for: url, in: model) {
            if existing.slotKind == .predicted { existing.probability = probability }
            touch(existing, for: existing.kind == .press ? timings.pressGrace : timings.maxUnused)
            return true
        }
        startLink(url, kind: .hover, in: model, from: webView, of: tab, probability: probability)
        return page(for: url, in: model) != nil
    }

    /// The link net no longer predicts what it predicted in `webView`'s page (its top guess
    /// changed or fell under its threshold): that page goes at once, unless the pointer rests
    /// on its link or it was pressed (`keeping`: the page the new prediction is for).
    func predictionEnded(in webView: WKWebView, keeping: URL? = nil) {
        if let keeping { predictions.setObject(keeping as NSURL, forKey: webView) }
        else { predictions.removeObject(forKey: webView) }
        let hoveredURL = hovered[ObjectIdentifier(webView)]
        drop(where: { page in
            page.kind == .hover && page.probability != nil && page.source === webView
                && !(keeping.map { Self.sameTarget(page.url, $0) } ?? false)
                && !(hoveredURL.map { Self.sameTarget(page.url, $0) } ?? false)
        }, .replaced)
    }

    /// The mouse button went down on `url` in `webView` (KiteWebView): the click follows in a
    /// moment, in this tab or another (⌘, the middle button, target=_blank).
    func pressLink(_ url: URL, in webView: WKWebView, of tab: Tab) {
        (lastPressTab, lastPressDate) = (tab, Date())
        // Another site only as hovering allows: Kite's load would carry its SameSite=Strict cookies.
        guard Self.hoverLoads(url, from: webView.url) || Self.site(url) == Self.site(webView.url),
              let model = linkAllowed(url, in: webView, of: tab, kind: .press) else { return }
        if let existing = page(for: url, in: model) {
            existing.kind = .press
            existing.pressed = Date()
            SlotAllocator.shared.pressed(existing.slotID)
            touch(existing, for: timings.pressGrace)
            return
        }
        startLink(url, kind: .press, in: model, from: webView, of: tab)
    }

    /// The page script found a link worth loading on screen in `webView`'s page: the first
    /// result of a search results page (`.result`), the next page (`.next`). Only for the tab on screen.
    func linkCandidate(_ url: URL, kind: Kind, in webView: WKWebView, of tab: Tab) {
        // The page chooses its rel=next: only its own path with another query, or what hovering allows.
        guard kind == .result || kind == .next,
              Self.hoverLoads(url, from: webView.url) || (kind == .next && Self.site(url) == Self.site(webView.url) && url.path == webView.url?.path),
              let model = linkAllowed(url, in: webView, of: tab, kind: Self.slotKind(kind, predicted: false)) else { return }
        if let existing = page(for: url, in: model) {
            if existing.base === tab { existing.lastNeeded = Date() }
            return
        }
        startLink(url, kind: kind, in: model, from: webView, of: tab)
    }

    /// Starts a link's hidden page; on the page's own origin with its session storage (read first:
    /// a few milliseconds).
    private func startLink(_ url: URL, kind: Kind, in model: BrowserModel, from webView: WKWebView, of tab: Tab,
                           probability: Float? = nil) {
        let sourceURL = webView.url
        let referrer = Self.referrer(for: url, from: sourceURL)
        let start = { [weak self, weak webView, weak tab, weak model] (storage: String?) in
            // The link may have changed, left the screen, or been pressed during the storage read.
            guard let self, let webView, let tab, let model, webView.url == sourceURL else { return }
            let slotKind = Self.slotKind(kind, predicted: probability != nil)
            guard self.linkAllowed(url, in: webView, of: tab, kind: slotKind) === model else { return }
            if kind == .hover {
                let current = probability == nil ? self.hovered[ObjectIdentifier(webView)] : self.predictions.object(forKey: webView) as URL?
                guard let current, Self.sameTarget(current, url) else { PreloadMetrics.skip(slotKind, "superseded"); return }
            }
            if let existing = self.page(for: url, in: model) {
                if kind == .press {
                    existing.kind = .press
                    existing.pressed = Date()
                    SlotAllocator.shared.pressed(existing.slotID)
                    self.touch(existing, for: self.timings.pressGrace)
                } else if probability != nil && existing.slotKind == .predicted { existing.probability = probability }
                return
            }
            guard self.startPage(url, kind: kind, isSearch: Self.isSearchResults(url) || Self.isResultRedirect(url), in: model, base: tab, source: webView,
                                 referrer: referrer, sessionStorage: storage, probability: probability),
                  let page = self.page(for: url, in: model) else {
                if probability != nil { Preconnect.hint(url, webView: webView) }
                return
            }
            if kind == .press { page.pressed = Date() }
        }
        // A Chromium tab clone already has the source's session storage before
        // the first script runs. Waiting for a separate read can start a second
        // request after a quick click has already opened the link.
        if webView.isChromium, ChromiumPreload.engine(for: url) == .chromium { start(nil); return }
        guard referrer != nil, let origin = Self.origin(url) else { start(nil); return }
        // Only the storage of the link's own origin: the page may have gone to another site
        // before this runs, and that site's storage must never reach the link's page.
        let read = "location.origin === \(Self.jsString(origin)) ? JSON.stringify(Object.entries(sessionStorage)) : null"
        ChromiumPreload.evaluate(read, in: webView, world: FeatureWorld.world) { result in
            let storage = result as? String
            start(storage.flatMap { $0 == "[]" || $0.utf8.count > 512 * 1024 ? nil : $0 })
        }
    }

    /// TabWebDelegate: a script navigates `tab`'s page to `url` (not a link activation). True when
    /// the user pressed that very link a moment ago and its page loaded: it is taken over too.
    static func wasJustPressed(_ url: URL, in tab: Tab) -> Bool {
        guard let instance, let model = tab.owner, let page = instance.page(for: url, in: model), page.base === tab,
              let pressed = page.pressed else { return false }
        return Date().timeIntervalSince(pressed) <= instance.timings.pressWindow
    }

    /// The page script: `url`'s link in `webView`'s page is no longer on screen.
    func linkOffScreen(_ url: URL, in webView: WKWebView) {
        drop(where: { $0.kind.isLink && $0.kind != .press && $0.source === webView && Self.sameTarget($0.url, url) }, .offScreen)
    }

    /// TabWebDelegate: `tab`'s page navigates by itself (a click that adopted nothing, a script,
    /// Back): the pages loaded for its links can no longer be opened from it. Another fragment of
    /// the same document is no navigation; a link pressed to open in a new tab stays for that tab.
    func tabNavigates(_ tab: Tab, to url: URL) {
        if let here = tab.webView?.url, Self.withoutFragment(here) == Self.withoutFragment(url) { return }
        for page in pages where page.kind.isLink && page.base === tab {
            let opened = Self.sameTarget(page.url, url)
            if page.kind != .press || opened { dropPage(page, opened ? .navigated : .stale) }
        }
    }

    /// The links `webView`'s page script should report leaving the screen.
    func watchedLinks(in webView: WKWebView) -> [(url: URL, kind: Kind)] {
        pages.filter { $0.kind.isLink && $0.source === webView }.map { ($0.url, $0.kind) }
    }

    /// TabWebDelegate: a click on a link opens a new tab (target=_blank) without a handle on this
    /// page. True when the user pressed that link and its page loaded: Kite opens the tab itself
    /// (`Tab.load`), which takes the page over.
    static func opensOwnTab(for url: URL, in model: BrowserModel) -> Bool {
        guard let instance, let page = instance.page(for: url, in: model), let pressed = page.pressed else { return false }
        return Date().timeIntervalSince(pressed) <= instance.timings.pressWindow + 1
    }

    // MARK: New tab page

    /// A new tab page is on screen in `model`'s window: what the user usually opens from one
    /// at this time of day loads hidden (NewTabPredictor).
    static func newTabShown(_ tab: Tab, in model: BrowserModel) {
        guard Predict.mode.preloads, Predict.allowed, mayPredict(in: model), NavJournal.mayRecord(tab: tab, in: model),
              tab.isNewTabPage, model.selectedTab === tab else { return }
        NewTabPredictor.shared.predict { url, probability in
            guard let url, Predict.allowed, model.selectedTab === tab, tab.isNewTabPage,
                  NavJournal.mayRecord(tab: tab, in: model) else { return }
            guard isSafeToPreload(url) else { PreloadMetrics.skip(.newTab, "unsafe"); return }
            guard PreloadTier(probability) != .ignore else { PreloadMetrics.skip(.newTab, "confidence"); return }
            let preloader = Preloader.shared
            if let existing = preloader.page(for: url, in: model) { existing.lastNeeded = Date(); return }
            if PreloadTier(probability) == .connect {
                PreloadMetrics.skip(.newTab, "connection")
                Preconnect.hint(url, in: model)
            } else if !preloader.startPage(url, kind: .newTab, isSearch: Self.isSearchResults(url), in: model, base: nil, probability: probability) {
                Preconnect.hint(url, in: model)
            }
        }
    }

    // MARK: Sweep

    /// Pages that hold only while something is on screen (links, a new tab page's guess) are
    /// checked when a window's tab selection, a page's address or a window's visibility changes.
    /// The timer is only for what none of these report.
    private var sweepTimer: Timer?
    private var sweepWindows: [NSObjectProtocol] = []
    private var sweepQueued = false
    private var selectionTokens: [ObjectIdentifier: (model: BrowserModel, token: BrowserModel.Token)] = [:]

    private func startSweeping() {
        for page in pages where page.kind.isLink || page.kind == .newTab {
            guard let model = page.model, selectionTokens[ObjectIdentifier(model)] == nil else { continue }
            let token = model.observe { [weak self] event in
                MainActor.assumeIsolated {
                    switch event {
                    case .selection: self?.sweep(); self?.sweepSoon()   // again once the old page has left the window
                    case .tab(_, .url), .tab(_, .loading): self?.sweepSoon()
                    default: break
                    }
                }
            }
            selectionTokens[ObjectIdentifier(model)] = (model, token)
        }
        guard sweepTimer == nil else { return }
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.sweep() } }
        timer.tolerance = 2
        RunLoop.main.add(timer, forMode: .common)
        sweepTimer = timer
        for name in [NSWindow.didMiniaturizeNotification, NSWindow.willCloseNotification, NSApplication.didHideNotification] {
            sweepWindows.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sweepSoon() }
            })
        }
    }

    /// Once what is under way (a window closing, a tab taking a page over) is done.
    private func sweepSoon() {
        guard !sweepQueued else { return }
        sweepQueued = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sweepQueued = false
                self.sweep()
            }
        }
    }

    /// Drops what can no longer be opened: a link whose page is not on screen any more (another
    /// tab selected, the window closed or minimised) or navigated (a page that changed its own
    /// URL with history.pushState handles its links itself: noted); a new tab page's guess once
    /// that page is gone.
    func sweep() {
        for page in pages {
            switch page.kind {
            case .hover, .press, .result, .next:
                guard let base = page.base, let view = base.webView else { dropPage(page, .offScreen); continue }
                if Self.carries(page), !Self.baseIsCurrent(page, in: view) {
                    dropPage(page, Self.openedItself(page, in: view) ? .navigated : .stale)
                } else if page.kind != .press, view.window?.isVisible != true || view.window?.isMiniaturized == true {
                    dropPage(page, .offScreen)
                }
            case .newTab:
                guard let model = page.model, let tab = model.selectedTab, tab.isNewTabPage,
                      Self.controller(of: model)?.window?.isVisible == true else { dropPage(page, .offScreen); continue }
            case .bar:
                break
            }
        }
        if !pages.contains(where: { $0.kind.isLink || $0.kind == .newTab }) {
            sweepTimer?.invalidate()
            sweepTimer = nil
            sweepWindows.forEach(NotificationCenter.default.removeObserver)
            sweepWindows = []
            for (_, entry) in selectionTokens { entry.model.removeObserver(entry.token) }
            selectionTokens = [:]
        }
    }

    // MARK: Adoption (Tab.swift calls these)

    /// The sound a page gets once it is `tab`'s: the tab's own mute, and muted whatever the tab
    /// says in runs where every page is (`-KiteMuteAll`, benchmarks), as `Tab.makeWebView` does.
    static func mutes(_ tab: Tab) -> Bool { tab.isMuted || Tab.mutesAllPages || Bench.enabled }

    /// Is `tab` a hidden page's tab? (TabWebDelegate: no history, favicon or reader detection
    /// before adoption.)
    static func isHidden(_ tab: Tab) -> Bool { instance?.pages.contains { $0.host === tab } ?? false }
    static func isHidden(_ webView: WKWebView) -> Bool { instance?.pages.contains { $0.host.webView === webView } ?? false }

    /// TabWebDelegate: the hidden page asked for something that would reach the user. Drops
    /// it and returns true when `tab` is a hidden page's tab.
    static func cancels(_ tab: Tab, _ reason: DropReason) -> Bool {
        guard let instance, let page = instance.pages.first(where: { $0.host === tab }) else { return false }
        instance.dropPage(page, reason)
        return true
    }

    /// The hidden web view's copy of the item its list carried (Tab: Back to the previous page).
    static func carriedItem(of host: Tab) -> WKBackForwardListItem? {
        instance?.pages.first { $0.host === host }?.carriedItem
    }

    /// TabLifecycle.handleMemoryPressure (rule 9).
    static func memoryPressure() {
        instance?.dropAll(.memoryPressure)
        Predict.noteMemoryPressure()
    }

    /// The hidden tab whose web view `tab` may take over instead of loading `url`, if any.
    /// Case (1), `tab` has no web view: any tab of the page's window, or a page it shows outside
    /// its tab strip (a Peek, a little window: `Tab.isFloatingPage`). Case (2), it shows a
    /// page: only the tab whose list the page carries, unchanged since the preload started,
    /// not in fullscreen, not a split pane and not driven by an agent; otherwise the page is
    /// dropped (the tab loads `url` itself).
    static func hostToAdopt(_ url: URL, by tab: Tab, sameSite: Bool = false) -> Tab? {
        guard let instance, !instance.waking, let model = tab.owner,
              let page = instance.page(for: url, in: model) ?? (sameSite && instance.adoptsSameSite ? instance.sameSitePage(for: url, in: model) : nil),
              let hidden = page.host.webView else { return nil }
        guard !tab.isPrivate, tab.agentClient == nil, !model.isAgentTab(tab), tab.isFloatingPage || model.allTabs.contains(tab) else { return nil }
        // A load that ended without a page (stopped by the blocker, cancelled): the tab loads it itself.
        guard hidden.isLoading || page.host.committedURL != nil else {
            PreloadMetrics.skip(page.slotKind, "adoptionFailed")
            instance.dropPage(page, .failed)
            return nil
        }
        if let current = tab.webView {
            guard page.base === tab, page.baseWebView === current, Self.baseIsCurrent(page, in: current),
                  current.fullscreenState == .notInFullscreen,
                  !tab.keepAlive, !AgentHooks.isControlled(current), !tab.showsFormResult, !isEdited(current),
                  !DevTools.isInspectorOpen(current) else {   // the Web Inspector would close with the view it inspects
                PreloadMetrics.skip(page.slotKind, "adoptionContext")
                // A link page of another tab stays for that tab; a typing page was for this one.
                if !page.kind.isLink || page.base === tab { instance.dropPage(page, page.kind.isLink ? .navigated : .stale) }
                return nil
            }
        }
        return page.host
    }

    /// The page a hidden page's carried history was taken from is still the one `current` shows (WebKit: its
    /// list's current item; Chromium: its document, ChromiumPreload).
    private static func baseIsCurrent(_ page: Page, in current: WKWebView) -> Bool {
        if let item = page.baseItem { return current.backForwardList.currentItem === item }
        return ChromiumPreload.carriedDocumentIsCurrent(page.host.webView, in: current)
    }

    /// A Chromium tab (no navigation policy tells the Preloader beforehand) committed the page's own address in a new
    /// document. history.pushState to it is the site's own doing (`sameDocumentNavigation`).
    private static func openedItself(_ page: Page, in current: WKWebView) -> Bool {
        guard let here = current.url, withoutFragment(here) == withoutFragment(page.url) else { return false }
        return ChromiumPreload.committedSince(page.host.webView, in: current)
    }

    private static func carries(_ page: Page) -> Bool { page.baseItem != nil || ChromiumPreload.carries(page.host.webView) }

    /// The address bar's hidden page of another address on `url`'s site (the same host, with or
    /// without "www."), for a load that is no link: the user went to that site after all, so
    /// the page goes on to `url` in the web view that already runs the site (`Tab.adoptPreloadedPage`).
    /// Never a search engine's results page (another search is another page), never a page that
    /// left the site on its own (a sign-in redirect).
    /// Self-tests of exact adoption turn `sameSitePage` off (every fixture page is on one host).
    var adoptsSameSite = true

    /// The same host, with or without "www." (what `sameSitePage` takes on).
    static func sameBareHost(_ a: URL, _ b: URL) -> Bool {
        let host = Self.site(a)
        return !host.isEmpty && host == Self.site(b)
    }

    private func sameSitePage(for url: URL, in model: BrowserModel) -> Page? {
        guard !Self.isSearchResults(url), Self.isSafeToPreload(url) else { return nil }
        let site = Self.site(url)
        guard !site.isEmpty else { return nil }
        return pages.last { page in
            page.kind == .bar && !page.isSearch && page.model === model && page.host.isLive
                && !(page.host.webView is ChromiumWebView)   // WebKit only: the way on to `url` is a script there
                && Self.site(page.url) == site && Self.site(page.host.webView?.url ?? page.url) == site
        }
    }

    /// The address the hidden page of `host` was loaded for.
    static func pageURL(of host: Tab) -> URL? {
        instance?.pages.first(where: { $0.host === host })?.url
    }

    /// Tab.adoptPreloadedPage moved the hidden tab's web view and state to `tab`; the rest of
    /// what a load of its own would have done: unmute, popups blocked again, blocked count,
    /// a carried list cleared for a new tab, the visit recorded (now, never before), reader
    /// detection, favicon, the chrome told, and in case (2) the window shows the new view.
    /// `retarget`: the page was another address of the site the user opened (`sameSitePage`);
    /// `Tab` takes it on to that address next, so the guessed page is no visit of the user's.
    static func didAdopt(_ webView: WKWebView, from host: Tab, by tab: Tab, replacing previous: WKWebView?, retarget: Bool = false) {
        guard let instance, let index = instance.pages.firstIndex(where: { $0.host === host }) else { return }
        let page = instance.pages.remove(at: index)
        instance.lastDrop = .adopted
        let headStart = PreloadMetrics.used(page.slotKind, tab: tab, since: page.startedAwake)
        page.expiry?.cancel()
        page.fullscreen = nil
        if page.kind.isLink { LinkPreload.watch(page.source) }
        webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        ChromiumPreload.didAdopt(webView, by: tab)
        WebKitPrivate.setPageMuted(webView, Self.mutes(tab))
        webView.setAllMediaPlaybackSuspended(false)
        tab.blockedCount = WebEngine.shared.blocker.blockedCount(for: webView)
        let committed = tab.committedURL != nil
        // A list carried for the selected tab, but the page opened in a new tab: only the page
        // stays (still provisional: at its commit, Tab.adoptedSpare).
        if previous == nil, page.base != nil, committed { WebKitPrivate.clearBackForwardList(webView) }
        if committed, !retarget { Features.didCommit(webView, tab: tab, navigation: nil) }
        if committed, !retarget, !webView.isLoading, let url = webView.url {
            HistoryStore.shared.recordVisit(url: url, title: webView.title ?? "")
            if url.scheme == "http", let host = url.host?.lowercased() { instance.visitedHTTPHosts.insert(host) }
            if tab.favicon == nil { FaviconStore.shared.load(for: tab, webView: webView) }
            Features.didFinish(webView, tab: tab)
        }
        for field: Tab.Field in [.url, .title, .loading, .progress, .navigation, .security, .audio] { tab.notify(field) }
        if previous != nil, let model = tab.owner, model.selectedTab === tab {
            controller(of: model)?.showSelectedTab()
        }
        PasswordManager.shared.webViewDidAdopt(webView)
        Predict.count(.pagesUsed)
        Predict.count(kind: page.slotKind.name, used: true)
        if page.slotID != 0, Predict.mode.preloads {
            // A same-site guess saved less than its page's whole load: no head start learned from it.
            SlotAllocator.shared.used(page.slotID, headStart: retarget ? nil : headStart)
        }
        if retarget { PreloadMetrics.feedback(page.slotKind.name, "sameSite") }
        if committed, !retarget, let owner = tab.owner, NavJournal.mayRecord(tab: tab, in: owner), let url = webView.url {
            NavJournal.shared.record(url: url, previousURL: previous?.url, tabID: tab.id, preloaded: true)
        }
        // A page opened: the other typing guesses of that window were wrong.
        if page.kind.isTyping, let model = page.model { instance.committed(in: model) }
        Task { @MainActor in withExtendedLifetime(page) {} }
    }

    // MARK: Tabs

    /// A sleeping tab woken ahead of time (at most `timings.maxWoken`).
    @MainActor final class Woken {
        weak var tab: Tab?
        weak var model: BrowserModel?
        var searchSelected = false
        var targeted: Bool {
            guard let tab else { return searchSelected }
            if searchSelected || tab === Preconnect.hoveredTabNow { return true }
            // A split's pane woken with the one under the pointer: a click on either shows both.
            return model?.inSameSplit(tab, Preconnect.hoveredTabNow) == true
        }
        var token: BrowserModel.Token?
        var expiry: DispatchWorkItem?
        var lastNeeded = Date()
        /// The pointer left or the prediction moved on: it waits out `tabGrace`.
        var lapsed = false
        /// SlotAllocator request id (0: none).
        var slotID = 0
        var probability: Float?
        let startedAwake = Tab.awakeNow()

        init(tab: Tab, model: BrowserModel) {
            self.tab = tab
            self.model = model
        }
    }

    private var wokenTabs: [Woken] = []
    /// The tab woken last, while it is one (self-tests).
    var woken: Tab? {
        validateWoken()
        return wokenTabs.last?.tab
    }
    /// Every tab woken ahead of time, oldest first.
    var wokenAll: [Tab] {
        validateWoken()
        return wokenTabs.compactMap(\.tab)
    }

    /// `probability`: the pointer net's; nil when the user points at the first tab or picked it in
    /// tab search (no guess: see `SlotRequest.isDirect`).
    func preloadTabs(_ tabs: [Tab], in model: BrowserModel, wakeFirst: Bool, probability: Float? = nil) {
        guard Predict.allowed, Self.mayPredict(in: model) else { return }
        validateWoken()
        let current = wakeFirst ? wokenTabs.first { $0.tab === tabs.first && $0.model === model } : nil
        let candidates = tabs.prefix(3).filter { Self.mayWake($0, in: model) }
        if !wakeFirst && !candidates.isEmpty { PreloadMetrics.skip(.woken, "connection") }
        for (index, tab) in candidates.enumerated() where current != nil || index > 0 || !wakeFirst {
            WebEngine.shared.prepareSpareWebView(for: model)
            Preconnect.hint(tab.url, in: model)
        }
        // The tab already woken is still the best guess (it is live now, so `mayWake` leaves it out).
        if let current {
            current.probability = current.targeted ? nil : probability
            touch(current, for: timings.maxUnused)
            if let tab = current.tab { wakePartners(of: tab, in: model, probability: probability) }
            return
        }
        // Only the tab named first wakes: when it may not (rule 4, an agent's…), its neighbour doesn't instead.
        guard wakeFirst, let lead = tabs.first else { return }
        if let first = candidates.first, first === lead {
            guard wake(first, in: model, probability: probability) else { return }
        } else if !lead.isLive || lead.owner !== model {
            return
        }
        // A pane of a split: clicking it shows every pane, so the sleeping ones wake with it.
        wakePartners(of: lead, in: model, probability: probability)
    }

    /// Wakes sleeping `first` (it may: `mayWake`) for `model`'s window; false when refused.
    @discardableResult
    private func wake(_ first: Tab, in model: BrowserModel, probability: Float?) -> Bool {
        guard !PageFullscreen.shared.isActive else { PreloadMetrics.skip(.woken, "fullscreen"); return false }
        guard let slotID = claimSlot(first.url, kind: .woken, isSearch: false, probability: probability) else {
            Preconnect.hint(first.url, in: model)
            return false
        }
        let entry = Woken(tab: first, model: model)
        waking = true   // a tab woken with a hidden page's URL loads itself: adopting would count as opening it
        first.loadInBackground(size: Self.pageSize(in: model))
        waking = false
        guard first.isLive else {
            PreloadMetrics.skip(.woken, "wakeFailed")
            SlotAllocator.shared.dropped(slotID, reason: .failed)
            return false
        }
        // Nobody opened it: it makes no sound and plays nothing until the user comes (`userTook`).
        if let webView = first.webView {
            WebKitPrivate.setPageMuted(webView, true)
            webView.setAllMediaPlaybackSuspended(true)
        }
        entry.slotID = slotID
        entry.probability = probability
        entry.token = model.observe { [weak self, weak entry, weak model] event in
            // Selected, or a pane of the split selected: it is on screen now.
            guard case .selection = event, let self, let entry, let model, let tab = entry.tab,
                  model.selectedTab === tab || model.inSameSplit(model.selectedTab, tab) else { return }
            self.slotUsed(entry)
            self.forget(entry)   // selected: it stays
            self.userTook(tab)
        }
        wokenTabs.append(entry)
        touch(entry, for: timings.maxUnused)
        Predict.count(.tabsPreloaded)
        Predict.count(kind: SlotKind.woken.name, used: false)
        return true
    }

    /// The other panes of `lead`'s split wake with it (or, woken already, stay awake): clicking
    /// one pane shows them all, so a pane still asleep would load only then. Room for them comes
    /// from stale wakes of other tabs, not from the split's own; past `maxWoken` the rest only
    /// get their connection warmed.
    private func wakePartners(of lead: Tab, in model: BrowserModel, probability: Float?) {
        let partners = model.splitPartners(of: lead)
        guard !partners.isEmpty else { return }
        for partner in partners {
            if let entry = entry(for: partner) {
                entry.probability = entry.targeted ? nil : probability
                touch(entry, for: timings.maxUnused)
                continue
            }
            guard Self.mayWake(partner, in: model) else { continue }
            if wokenTabs.count >= timings.maxWoken,
               let stale = wokenTabs.first(where: { entry in
                   !entry.targeted && entry.tab !== lead && !model.inSameSplit(entry.tab, lead)
               }) {
                sleep(stale, reason: .evicted)
            }
            WebEngine.shared.prepareSpareWebView(for: model)
            wake(partner, in: model, probability: probability)
        }
    }

    /// `loadInBackground` of the tab being woken is running (see `hostToAdopt`).
    private var waking = false

    /// A woken tab is one only while it is awake, in the window it was woken in and not
    /// selected. Otherwise it is the user's again (moved to another window, selected: what its
    /// load held back happens now) or gone (put to sleep elsewhere, closed), and is forgotten.
    private func validateWoken() {
        for entry in wokenTabs {
            guard let tab = entry.tab else { forget(entry); continue }
            guard tab.isLive, let model = entry.model, tab.owner === model, model.selectedTab !== tab,
                  !model.inSameSplit(model.selectedTab, tab) else {
                let taken = tab.isLive   // still awake but not ours any more: the user did something with it
                if taken { slotUsed(entry) }
                forget(entry)
                if taken { userTook(tab) }
                continue
            }
        }
    }

    private func entry(for tab: Tab) -> Woken? {
        validateWoken()
        return wokenTabs.first { $0.tab === tab }
    }

    /// The user has the woken tab now: what its load held back until then (TabWebDelegate.didFinish:
    /// the history visit; PasswordManager: fill on load).
    private func userTook(_ tab: Tab) {
        guard let webView = tab.webView else { return }
        WebKitPrivate.setPageMuted(webView, Self.mutes(tab))
        webView.setAllMediaPlaybackSuspended(false)
        if !tab.isPrivate, !webView.isLoading, tab.committedURL != nil, let url = webView.url {
            HistoryStore.shared.recordVisit(url: url, title: webView.title ?? "")
        }
        PasswordManager.shared.webViewDidAdopt(webView)
    }

    /// Is `tab` a tab woken ahead of time, not (yet) the user's? Its load is no visit and no
    /// use of the tab: TabWebDelegate.didFinish, Tab.didCommit, TabLifecycle.sweep.
    static func isWoken(_ tab: Tab) -> Bool {
        guard let instance, instance.wokenTabs.contains(where: { $0.tab === tab }) else { return false }
        return instance.entry(for: tab) != nil
    }

    /// The pointer is over a woken tab again: it stays awake while the pointer is there.
    static func pointerEntered(_ tab: Tab) {
        guard let instance else { return }
        // A split's panes were woken together: they stay together.
        for pane in [tab] + (tab.owner?.splitPartners(of: tab) ?? []) {
            if let entry = instance.entry(for: pane) { instance.touch(entry, for: instance.timings.maxUnused) }
        }
    }

    /// TabWebDelegate: a woken tab's page started a download nobody asked for. It sleeps
    /// again (after WebKit returned from the callback); true when `tab` is such a tab.
    static func cancelsWoken(_ tab: Tab) -> Bool {
        guard let instance, instance.entry(for: tab) != nil else { return false }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { if let entry = instance.entry(for: tab) { instance.sleep(entry) } }
        }
        return true
    }

    /// Preload candidate tabs from Tab Search: resumes a compacted first match,
    /// releases superseded search wakes and stale non-search wakes immediately, wakes #1 when asked,
    /// holds it against pointer churn, and warms connections + a spare web view for #2 and #3.
    func preloadTabSearch(_ tabs: [Tab], in model: BrowserModel, wakeFirst: Bool, probability: Float = 0.95) {
        guard Predict.allowed, Self.mayPredict(in: model), !tabs.isEmpty else { return }
        validateWoken()
        if wakeFirst, let first = tabs.first {
            // Drop any previous search-held wake for another tab immediately so no stale process lingers.
            for other in wokenTabs where other.model === model && other.searchSelected && other.tab !== first {
                other.searchSelected = false
                if !other.targeted { sleep(other, reason: .replaced) }
            }
            if first.isCompacted { first.resumeIfCompacted(prewarmed: true) }
            if Self.mayWake(first, in: model) {
                // While Tab Search is active, stale sidebar hover wakes should not block the search match.
                let atWakeCap = wokenTabs.count >= timings.maxWoken
                let atBudget = pages.count + wokenTabs.count >= timings.budget
                if (atWakeCap || atBudget),
                   let stale = wokenTabs.first(where: { !$0.searchSelected && $0.tab !== first }) {
                    sleep(stale, reason: .evicted)
                }
            }
        }
        preloadTabs(tabs, in: model, wakeFirst: wakeFirst, probability: wakeFirst ? nil : probability)
        if wakeFirst, let first = tabs.first, Self.isWoken(first) {
            holdTabSearch(first)
        }
    }

    // A pointer prediction can already have woken the search result.
    func holdTabSearch(_ tab: Tab) {
        guard let entry = entry(for: tab) else { return }
        entry.searchSelected = true
        entry.probability = nil
        touch(entry, for: timings.maxUnused)
    }

    func endTabSearch(_ tab: Tab) {
        guard let entry = entry(for: tab) else { return }
        entry.searchSelected = false
        if !entry.targeted { sleep(entry, reason: .replaced) }
    }

    /// Immediately drops a closed-tab hidden page preloaded for Tab Search when no longer needed.
    func dropTabSearchClosed(_ url: URL, in model: BrowserModel) {
        drop(where: { $0.kind == .bar && $0.model === model && Self.sameTarget($0.url, url) }, .replaced)
    }

    func pointerLeft(in model: BrowserModel) {
        validateWoken()
        for entry in wokenTabs where entry.model === model && !entry.searchSelected { entry.lapsed = true; schedule(entry, after: timings.tabGrace) }
    }

    /// Keep a short handoff window when the prediction moves. The slot budget
    /// still bounds speculative work, and an actual hover takes priority.
    func pointerPredictionChanged(in model: BrowserModel, keeping: Tab?) {
        validateWoken()
        for entry in wokenTabs where entry.model === model && entry.tab !== keeping && !entry.targeted
            && !model.inSameSplit(entry.tab, keeping) {
            entry.lapsed = true
            schedule(entry, after: timings.tabGrace)
        }
    }

    /// A sleeping tab of the user's own in that window whose page may load (https, or http
    /// it already showed; nothing that changes something).
    private static func mayWake(_ tab: Tab, in model: BrowserModel) -> Bool {
        guard !tab.isLive, tab.owner === model, tab !== model.selectedTab, !tab.isPrivate, tab.agentClient == nil,
              !model.isAgentTab(tab), model.allTabs.contains(tab) else { return false }
        return isWakeable(tab)
    }

    /// A sleeping tab's page that may load ahead of time: a web page whose URL changes nothing
    /// and that is not the answer to a submitted form (loading it again would send the form again).
    static func isWakeable(_ tab: Tab) -> Bool {
        guard !tab.showsFormResult, let url = tab.url, let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { return false }
        return !changesSomething(url)
    }

    private func touch(_ entry: Woken, for seconds: TimeInterval) {
        entry.lapsed = false
        entry.lastNeeded = Date()
        schedule(entry, after: seconds)
    }

    private func schedule(_ entry: Woken, after seconds: TimeInterval) {
        entry.expiry?.cancel()
        let work = DispatchWorkItem { [weak self, weak entry] in
            MainActor.assumeIsolated {
                guard let self, let entry, self.wokenTabs.contains(where: { $0 === entry }) else { return }
                if entry.targeted { self.touch(entry, for: self.timings.maxUnused) }
                else { self.sleep(entry) }
            }
        }
        entry.expiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// A woken tab sleeps again (`Tab.discard` keeps its back/forward list), unless the
    /// user selected it, it is on screen (split pane), in fullscreen, playing or driven by an agent.
    private func sleep(_ entry: Woken, reason: SlotDropReason = .unused) {
        validateWoken()
        guard wokenTabs.contains(where: { $0 === entry }), let tab = entry.tab else { forget(entry); return }   // the user's by now: it stays
        forget(entry, reason: reason)
        guard let webView = tab.webView, tab.owner?.selectedTab !== tab, !tab.keepAlive,
              webView.fullscreenState == .notInFullscreen, !AgentHooks.isControlled(webView) else {
            userTook(tab)   // on screen or driven by an agent: in use after all, with its sound back
            return
        }
        tab.discard(evenIfAudible: true)   // unused: it never stays loaded, whatever its page does
    }

    private func forget(_ entry: Woken, reason: SlotDropReason = .unused) {
        // Not used (a use was reported before): asleep again, closed, or moved on.
        if entry.slotID != 0 {
            PreloadMetrics.dropped(.woken, reason: String(describing: reason), tab: entry.tab, since: entry.startedAwake)
            SlotAllocator.shared.dropped(entry.slotID, reason: reason)
        }
        entry.slotID = 0
        if let token = entry.token { entry.model?.removeObserver(token) }
        entry.token = nil
        entry.expiry?.cancel()
        entry.expiry = nil
        wokenTabs.removeAll { $0 === entry }
    }

    // MARK: Slots (SlotAllocator, docs/predict-nets/slots.md)

    private var nextSlotID = 1

    /// One admission decision covers page and wake limits, ranking and outcome tracking.
    private func claimSlot(_ url: URL?, kind: SlotKind, isSearch: Bool, probability: Float?, ownLink: Bool = false) -> Int? {
        let allocator = SlotAllocator.shared
        allocator.limits = SlotPolicy.Limits(slots: timings.budget, wokenTabs: timings.maxWoken, perMinute: timings.rateLimit,
                                             searchPerMinute: timings.searchLimit, sitePerMinute: timings.siteLimit)
        let id = nextSlotID
        nextSlotID += 1
        let now = Date()
        var request = SlotRequest(id: id, kind: kind, hostKey: url.map(allocator.hostKey) ?? 0, probability: probability,
                                  isSearch: isSearch, isPress: kind == .press, started: now, lastNeeded: now)
        request.ownLink = ownLink
        switch allocator.admit(request, held: heldSlots(), now: now) {
        case .reject(let reason):
            PreloadMetrics.skip(kind, reason.rawValue)
            return nil
        case .admit: break
        case .admitEvicting(let ids):
            for victim in ids {
                if let page = pages.first(where: { $0.slotID == victim && $0.kind != .press }) { dropPage(page, .evicted) }
                if let woken = wokenTabs.first(where: { $0.slotID == victim }) { sleep(woken, reason: .evicted) }
            }
        }
        return id
    }

    private func heldSlots() -> [SlotRequest] {
        let live = SlotAllocator.shared.policy.live
        var held: [SlotRequest] = []
        for page in pages {
            guard var request = live[page.slotID] else { continue }
            request.isPress = page.kind == .press
            request.lastNeeded = page.lastNeeded
            request.probability = page.probability
            request.progress = page.host.layoutAt == nil ? page.host.progress : 1
            held.append(request)
        }
        for entry in wokenTabs {
            guard var request = live[entry.slotID], let tab = entry.tab else { continue }
            request.isPress = entry.targeted
            request.lapsed = entry.lapsed && !entry.targeted
            request.lastNeeded = entry.lastNeeded
            request.probability = entry.probability
            request.progress = tab.layoutAt == nil ? tab.progress : 1
            held.append(request)
        }
        return held
    }

    private func slotUsed(_ entry: Woken) {
        guard entry.slotID != 0, Predict.mode.preloads else { return }
        let lead = entry.tab.map { PreloadMetrics.used(.woken, tab: $0, since: entry.startedAwake) }
        SlotAllocator.shared.used(entry.slotID, headStart: lead)
        entry.slotID = 0
        Predict.count(.tabsUsed)
        Predict.count(kind: SlotKind.woken.name, used: true)
    }

    static func slotKind(_ kind: Kind, predicted: Bool, isSearch: Bool = false) -> SlotKind {
        switch kind {
        case .bar: return isSearch ? .barSearch : .bar
        case .newTab: return .newTab
        case .hover: return predicted ? .predicted : .hover
        case .press: return .press
        case .result: return .result
        case .next: return .next
        }
    }

    static func slotReason(_ reason: DropReason) -> SlotDropReason {
        switch reason {
        case .replaced, .requested, .stale: return .replaced
        case .unused, .offScreen: return .unused
        case .evicted: return .evicted
        case .memoryPressure: return .memoryPressure
        case .mode, .forget, .disallowed: return .disallowed
        case .navigated: return .failed   // censored
        default: return .failed
        }
    }

    // MARK: Everything

    func dropAll() { dropAll(.requested) }

    private func dropAll(_ reason: DropReason) {
        lookingUp = nil
        lastTyping = nil
        predictions.removeAllObjects()
        hovered.removeAll()
        for page in pages { dropPage(page, reason) }
        for entry in wokenTabs {
            if reason == .forget { entry.slotID = 0 }
            sleep(entry, reason: Self.slotReason(reason))
        }
    }

    #if DEBUG
    /// Self-tests: forget the rate limit's history.
    func resetSearchLimitForTesting() { SlotAllocator.shared.resetRatesForTesting() }
    /// Self-tests: forget sites that handle their own links and documents typed into.
    /// Whether `url` passes the link gate (`linkAllowed`), rate limits and budget aside.
    func linkPassesGateForTesting(_ url: URL, in webView: WKWebView, of tab: Tab) -> Bool {
        linkAllowed(url, in: webView, of: tab) != nil
    }

    func resetLinkStateForTesting() {
        selfNavigatingOrigins.removeAll()
        editedDocuments.removeAllObjects()
    }
    #endif
}
