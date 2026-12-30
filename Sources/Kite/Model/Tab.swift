import AppKit
import WebKit

/// One browser tab. The WKWebView is created lazily (restored and background tabs
/// cost nothing until shown) and can be discarded again by `TabLifecycle`; the
/// back/forward list survives through `interactionState`.
@MainActor
final class Tab: NSObject {
    enum Kind: String, Codable { case normal, pinned, favorite }

    let id: UUID
    var kind: Kind
    /// Pinned tabs and favorites remember the URL they were pinned with (Arc's
    /// "back to pinned URL").
    var homeURL: URL?
    private(set) var url: URL? { didSet { if url != oldValue { searchVector = nil; searchDescription = nil; forgetFrame() } } }
    private(set) var title: String { didSet { if title != oldValue { searchVector = nil } } }
    var searchVector: [Float]?
    /// The page's heading and description, for tab search (the vector is made when it is needed).
    var searchDescription: String?
    var favicon: NSImage? { didSet { notify(.favicon) } }
    private(set) var isLoading = false
    private(set) var progress: Double = 0
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var hasOnlySecureContent = false
    /// The URL of the document on screen (set at each main-frame commit).
    private(set) var committedURL: URL?
    /// A load the user (or the app) started — address bar, bookmarks, back/forward,
    /// reload — is pending: its URL may be shown before it commits.
    private(set) var userNavigationPending = false
    /// That load's WKNavigation (nil when WebKit returned none). A different navigation
    /// starting while it is pending means the page superseded it (see
    /// `didStartMainFrameNavigation`). Strong: WebKit frees a superseded navigation,
    /// and a freed one could not be told apart from "unknown".
    private var userNavigation: WKNavigation?
    /// Requests blocked by the ad blocker on the current page.
    var blockedCount = 0 { didSet { if blockedCount != oldValue { notify(.blocked) } } }
    var lastActive = Date() { didSet { lastActiveAwake = Tab.awakeNow() - max(0, Date().timeIntervalSince(lastActive)) } }
    /// `lastActive` on the clock that stops while the Mac sleeps (seconds). What puts a tab to sleep, compacts it
    /// or trims its caches is how long it went unused while the Mac was awake (`idleSeconds`): by the wall clock,
    /// a night with the lid closed made every background tab hours idle at once, and they all reloaded in the
    /// morning. Chrome's Memory Saver counts the same way (`base::LiveTicks`). A date set in the past (a restored
    /// session, tests) counts as that long ago.
    private var lastActiveAwake = Tab.awakeNow()
    /// Seconds the Mac has been awake since boot.
    static func awakeNow() -> TimeInterval { TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
    /// How long the tab has gone unused, not counting the time the Mac slept.
    var idleSeconds: TimeInterval { max(0, Tab.awakeNow() - lastActiveAwake) }

    /// `visitScore` decayed to now (half-life one day).
    var visits: Double { visitScore * pow(0.5, max(0, Date().timeIntervalSince(visitScoreAt)) / 86_400) }
    /// BrowserWindowController.showSelectedTab: the tab came on screen / left it. A stay of 3 s or more counts as a visit
    /// (flicking through tabs with ⌃Tab does not).
    func didBecomeSelected() { shownAt = Tab.awakeNow() }
    func didLeaveSelection() {
        guard shownAt > 0 else { return }
        if Tab.awakeNow() - shownAt >= 3 { addVisit() }
        shownAt = 0
    }
    private func addVisit() {
        visitScore = visits + 1
        visitScoreAt = Date()
    }
    #if DEBUG
    func setVisitsForTesting(_ count: Double) { visitScore = count; visitScoreAt = Date() }
    func setAudibleEndedForTesting(secondsAgo: TimeInterval) { audibleEndedAt = Tab.awakeNow() - secondsAgo }
    func setShowsPDFForTesting(_ pdf: Bool) { showsPDF = pdf }
    func setLoadStartedForTesting(secondsAgo: TimeInterval) { loadStartedAt = Tab.awakeNow() - secondsAgo }
    #endif
    /// When this tab was opened or restored in this run (auto-archive never counts
    /// time from before it: not the days Kite was closed, nor a restored session's age).
    var openedAt = Date()
    /// The page on screen is the answer to a submitted form (its main-frame request was a
    /// POST): loading it again would send the form again, so it is never loaded ahead of
    /// time (Predict/Preloader). `pendingLoadIsPOST`: the navigation the policy just allowed.
    var pendingLoadIsPOST = false
    var showsFormResult = false
    /// The last main-frame commit (TabLifecycle frees the back/forward cache a while after it).
    var lastCommit = Date()
    /// The back/forward cache was dropped since that commit.
    var backForwardCacheCleared = false
    /// Its web content process gave memory back since the tab was last on screen.
    var memoryReleased = false
    /// Tier 1 compaction: web content process was compacted and kept suspended after 20 min idle.
    var isCompacted = false
    /// When Tier 1 compaction happened (nil when live/awake).
    var compactedAt: Date?
    /// Saved back/forward list for a tab without a live web view.
    var interactionState: TabState?
    /// Cached `webView.interactionState` so periodic session saves don't synchronously
    /// archive every live WKWebView on the main thread every few seconds.
    private var cachedInteractionState: TabState?
    private var interactionStateDirty = true
    let isPrivate: Bool
    /// URL of a link under the mouse, for the status bubble.
    var hoveredLink: URL? { didSet { if hoveredLink != oldValue { notify(.hover) } } }
    /// The hovered link, when its page may load ahead of time as the button goes down on it
    /// (a link of the main frame, not a download).
    var preloadableLink: URL?
    var isAudible = false {
        didSet {
            guard isAudible != oldValue else { return }
            if oldValue { audibleEndedAt = Tab.awakeNow() }
            notify(.audio)
        }
    }
    /// When the page last stopped playing sound (awake clock, `Tab.awakeNow`): a tab heard a moment ago
    /// is not slept (paused between two tracks, Chrome's one-minute audio protection).
    private(set) var audibleEndedAt: TimeInterval?
    /// Discard protections (TabLifecycle.protection). The user typed into a field of the page on screen
    /// (a trusted `input` event in any frame: forms, chat boxes, editors), until the next main-frame
    /// commit or same-document navigation: sleeping the tab would lose text that WebKit's saved form
    /// state does not always bring back (scripted editors).
    var hadUserEdits = false
    /// Slept with text typed into it: the page that comes back (its form state restored) is still protected.
    private var editsSurviveNextCommit = false
    /// A video of the page plays in picture in picture (WebKit's UI delegate tells).
    var isInPictureInPicture = false
    /// The main frame shows a PDF (its scroll position and annotations are lost on reload).
    private(set) var showsPDF = false
    /// The MIME type of the main-frame response the policy just allowed (becomes `showsPDF` at commit).
    var pendingMainFrameMIMEType: String?
    /// When the current main-frame load started (awake clock): a page loading for minutes is not "loading".
    private(set) var loadStartedAt: TimeInterval = 0
    private(set) var layoutAt: TimeInterval?
    private(set) var loadEndedAt: TimeInterval?
    private var adoptedBeforeCommit = false
    /// How often the user came back to this tab lately: +1 per visit of 3 s or more, halving every day
    /// (TabLifecycle: frequently visited tabs may skip the proactive sleep, `-KiteKeepFrequentTabs`).
    private(set) var visitScore: Double = 0
    private var visitScoreAt = Date()
    /// Awake-clock time the tab last came on screen (0: not on screen since launch).
    private var shownAt: TimeInterval = 0
    var isMuted = false
    /// Arc: the pinned-tab folder holding this tab (`Space.folders`).
    var folderID: UUID?
    /// On screen although not selected (Arc split view): TabLifecycle keeps it loaded. A tab compacted while
    /// hidden comes back on screen this way without being selected: its process is resumed here.
    var keepAlive = false { didSet { if keepAlive, !oldValue { resumeIfCompacted(prewarmed: false) } } }
    /// Shown outside the tab strip (a Peek, a little window): not in its model's tabs, yet it may
    /// take over a page its window loaded ahead of time (Preloader.hostToAdopt).
    var isFloatingPage = false
    /// Opened by a page's script (window.open), not by a link the user clicked or a menu: when
    /// the ad blocker stops its first load it is a popup and closes without a word.
    var openedByScript = false
    /// Brave tab group membership (see TabGroups.swift).
    var groupID: UUID?
    /// The AI agent that opened this tab (its MCP client name), nil for the user's own
    /// tabs. Runtime only: agents' tabs never reach the session (AgentTabs.swift).
    var agentClient: String?

    private var inspection: VideoInspectionCache?
    var videoInspection: VideoInspectionCache {
        if let inspection { return inspection }
        let cache = VideoInspectionCache()
        inspection = cache
        return cache
    }

    func resetVideoInspection() {
        inspection?.reset()
        inspection = nil
    }

    weak var owner: BrowserModel?
    private(set) var webView: WKWebView? { didSet { if oldValue !== webView { forgetFrame() } } }
    private var observations: [NSKeyValueObservation] = []
    private var audioObserver: AudioObserver?
    /// Configuration handed to us by WebKit for window.open; must be used as is.
    private var pendingConfiguration: WKWebViewConfiguration?
    /// A Chromium tab the engine already made for this one (a page's popup or target=_blank link).
    private var pendingChromiumView: ChromiumWebView?
    private lazy var delegate = TabWebDelegate(tab: self)

    enum Field { case title, url, favicon, loading, progress, navigation, blocked, hover, audio, security }

    init(id: UUID = UUID(), url: URL?, title: String = "", kind: Kind = .normal, isPrivate: Bool = false) {
        self.id = id
        self.url = url
        self.title = title
        self.kind = kind
        self.isPrivate = isPrivate
        if kind != .normal { homeURL = url }
    }

    /// For window.open: WebKit requires the new web view to use its configuration.
    convenience init(openerConfiguration: WKWebViewConfiguration, isPrivate: Bool) {
        self.init(url: nil, isPrivate: isPrivate)
        pendingConfiguration = openerConfiguration
        openedByPage = true
    }

    /// A tab a Chromium page opened: the engine made its page already (ChromiumWindowDelegate).
    convenience init(chromiumWebView: ChromiumWebView, isPrivate: Bool) {
        self.init(url: nil, isPrivate: isPrivate)
        pendingChromiumView = chromiumWebView
        openedByPage = true
    }

    /// The engine a new web view for this tab uses (docs/chromium-engine.md, "Modes").
    var preferredEngine: EngineMode.Engine {
        guard EngineMode.running != .webkit, ChromiumRuntime.shared.isStarted else { return .webkit }
        let target = interactionState.flatMap { ChromiumTabState.currentURL($0.data) } ?? url
        return EngineMode.engine(for: target, isPrivate: isPrivate)
    }

    /// window.open: the page drives its first navigation (shown once it commits).
    private var openedByPage = false
    /// A page opened this tab (window.open, a link with target): it may hold a handle on it.
    var isOpenedByPage: Bool { openedByPage }
    /// The web view is WebEngine's spare: its about:blank leaves the back list at the first commit.
    private var adoptedSpare = false

    var isLive: Bool { webView != nil }

    /// What the address bar shows. While a page-initiated navigation is still
    /// provisional (a link, a script redirect, a form), that is the committed URL,
    /// so a page can't make the bar show a URL it never reached. User-initiated
    /// loads show their target at once (Chrome's pending-entry rule).
    var displayURL: URL? {
        if userNavigationPending { return url }
        return committedURL ?? (openedByPage ? nil : url)
    }

    /// Brave's connection states for the page on screen.
    enum Security { case secure, mixedContent, insecure, internalPage, file, none }

    var security: Security {
        guard let url = committedURL ?? displayURL else { return .none }
        switch url.scheme?.lowercased() {
        case "https":
            // Secure only with a server trust and nothing loaded over plain http.
            guard let webView, committedURL != nil else { return .none }
            // The user visited it despite an invalid certificate.
            if CertificateExceptions.isBypassed(host: url.host, isPrivate: isPrivate) { return .insecure }
            return webView.serverTrust != nil && hasOnlySecureContent ? .secure : .mixedContent
        case "http": return .insecure
        case InternalPages.scheme?, "about": return .internalPage
        case "file": return .file
        default: return .none
        }
    }
    /// A tab a page just opened has no address yet either, but its page exists (WebKit's configuration or Chromium's
    /// view waits for it): taken for a New Tab, the window showed that instead of the page.
    var isNewTabPage: Bool { url == nil && webView == nil && pendingConfiguration == nil && pendingChromiumView == nil }
    /// The user's own name for the tab (Customize ▸ Rename…, Ardia); nil = the page's title.
    var customTitle: String? { didSet { if customTitle != oldValue { notify(.title) } } }
    var displayTitle: String {
        if let customTitle, !customTitle.isEmpty { return customTitle }
        if !title.isEmpty { return title }
        if let host = url?.host { return host }
        return url == nil ? "New Tab" : (url?.absoluteString ?? "")
    }

    // MARK: Web view lifecycle

    static let mutesAllPages = LaunchArguments.bool("KiteMuteAll")

    /// `size`: for a web view that loads before it is shown (a background tab), the size
    /// of the page area it will be shown in, so the page lays out once, at its real size.
    @discardableResult
    func makeWebView(size: NSSize? = nil) -> WKWebView {
        if let webView { return webView }
        let engine = pendingChromiumView != nil ? .chromium : pendingConfiguration != nil ? .webkit : preferredEngine
        // A page loaded ahead of time in either engine (the Preloader picked the one this load would use).
        if pendingChromiumView == nil, pendingConfiguration == nil, let url, interactionState == nil, let adopted = adoptPreloadedPage(url) { return adopted }
        let webView: KiteWebView
        var restoredByEngine = false
        var resumingPreload = false
        if let pending = pendingChromiumView {
            webView = pending
            pendingChromiumView = nil
        } else if let pendingConfiguration {
            webView = KiteWebView(frame: .zero, configuration: pendingConfiguration)
        } else if engine == .chromium, let slept = ChromiumSleep.wake(self) {
            webView = slept   // its discarded page, with its history and page state (ChromiumSleep)
            // A click can take an unfinished preload. Its last committed entry is
            // still the source. Resume the destination on that same history.
            resumingPreload = adoptedBeforeCommit && committedURL == nil
            if resumingPreload { interactionState = nil }
            restoredByEngine = !resumingPreload
        } else if engine == .chromium, let chromium = makeChromiumWebView() {
            webView = chromium.view
            restoredByEngine = chromium.restored
        } else if let spare = WebEngine.shared.takeSpareWebView(isPrivate: isPrivate) {
            webView = spare   // its web content process is already running
            adoptedSpare = true
        } else {
            let configuration = WebEngine.shared.makeConfiguration(isPrivate: isPrivate, group: owner?.privateGroup ?? .user)
            Bench.mark("webConfiguration")
            webView = KiteWebView(frame: .zero, configuration: configuration)
            Bench.mark("webViewCreated")
        }
        if let size, size.width > 0, size.height > 0 { webView.setFrameSize(size) }
        let configuration = webView.configuration
        if AppDelegate.isBackground { AgentHeadless.ignoreOcclusion(webView) }   // test windows are off-screen
        #if DEBUG
        if WebKitPrivate.muteVerificationPages { WebKitPrivate.setPageMuted(webView, true) }
        #endif
        // `-KiteMuteAll YES` (launch argument only): every page is muted from its creation, so
        // automated runs that play real media (scripts/blocker-compare/youtube-ads.py) are silent.
        // The page cannot tell: its own `muted` / `volume` are unchanged.
        if Tab.mutesAllPages { WebKitPrivate.setPageMuted(webView, true) }
        // A tab muted while asleep (or muted, then slept and woken) stays muted: the
        // mute belongs to the tab, the new web view starts unmuted.
        if isMuted { WebKitPrivate.setPageMuted(webView, true) }
        pendingConfiguration = nil
        webView.navigationDelegate = delegate
        webView.uiDelegate = delegate
        PageFullscreen.shared.attach(webView)
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.autoresizingMask = [.width, .height]
        webView.underPageBackgroundColor = .windowBackgroundColor
        self.webView = webView
        hasPainted = false
        layoutAt = nil
        loadEndedAt = nil
        adoptedBeforeCommit = resumingPreload
        hasBeenPresented = false
        WebKitPrivate.observeRenderingProgress(webView, Bench.renderingEvents)
        if Bench.enabled { WebKitPrivate.setPageMuted(webView, true) }   // benchmark pages never make a sound
        observe(webView)
        Features.webViewCreated(webView, tab: self)
        if let url, Self.needsAppLoad(url) { allowedInternalLoad = url }   // restoring a kite:// tab
        // The request goes out only once WebKit has started this web view's web content
        // process (~100 ms after the load call, longer at launch): connect meanwhile.
        if interactionState != nil || url.map(Self.isLoadable) == true { Preconnect.hint(url, webView: webView, predictive: false) }
        if restoredByEngine {
            interactionState = nil
            // A wake can start loading synchronously. Install the tab's observers and delegates first.
            (webView as? ChromiumWebView)?.page.loadIfNeeded?()
        } else if let state = interactionState, ChromiumTabState.isChromium(state.data) != (webView is ChromiumWebView) {
            // Saved by the other engine (the mode or a site rule changed): its current page, without the history.
            interactionState = nil
            let target = (ChromiumTabState.isChromium(state.data) ? ChromiumTabState.currentURL(state.data) : nil) ?? url
            if let target, Self.isLoadable(target) { beginUserNavigation(webView.load(URLRequest(url: target))) }
        } else if let state = interactionState {
            webView.interactionState = state.data   // replaces the spare's list too
            interactionState = nil
            adoptedSpare = false
        } else if let url, Self.isLoadable(url) {
            beginUserNavigation(webView.load(URLRequest(url: url)))
            Bench.mark("firstLoadCall")
        }
        if let url, Self.isLoadable(url), !(webView is ChromiumWebView) { prepareBlocker(for: url, in: configuration.userContentController) }
        return webView
    }

    // MARK: Engine switching (docs/chromium-engine.md, "Modes")

    /// The live page is on the other engine than `url` opens in (EngineMode.engine(for:)).
    func needsEngineSwitch(for url: URL) -> Bool {
        guard let webView, EngineMode.running != .webkit, ChromiumRuntime.shared.isStarted else { return false }
        let current: EngineMode.Engine = webView is ChromiumWebView ? .chromium : .webkit
        let wanted = EngineMode.engine(for: url, isPrivate: isPrivate)
        guard wanted != current else { return false }
        // Only websites move: Kite's own pages, files and the like stay where they load.
        return ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }

    /// Opens `url` in a new web view on the engine it belongs to, replacing the live one. Back and Forward start
    /// over (the engines' histories can't be joined); the window shows the new page at once.
    func switchEngine(to url: URL, referrer: String? = nil) {
        // The site's sign-ins cross with it (EngineLoginMigration: that site's cookies and the page's localStorage,
        // only what changed).
        if EngineMode.running != .webkit, !isPrivate {
            let left = webView, leaving: EngineMode.Engine = left is ChromiumWebView ? .chromium : .webkit
            Task { @MainActor [weak self] in
                var storage: EngineLoginMigration.PageStorage?
                if let left { storage = await EngineLoginMigration.storage(of: left, for: url) }
                let late = await EngineLoginMigration.shared.syncSite(url, leaving: leaving, storage: storage)
                guard let self, self.owner != nil else { return }
                self.performEngineSwitch(to: url)
                // Slow to arrive: the page opened signed out. Once it is there, load it again (nothing typed yet).
                let opened = self.webView
                if let late, await late.value, self.webView === opened, !self.hadUserEdits,
                   self.webView?.url?.host == nil || self.webView?.url?.host == url.host { self.reload() }
            }
            return
        }
        performEngineSwitch(to: url)
    }

    private func performEngineSwitch(to url: URL) {
        let size = webView?.bounds.size
        discard(evenIfAudible: true)   // the mute stays with the tab (makeWebView applies it)
        // Discarding put a Chromium page to sleep in place (ChromiumSleep): it is left for good, or the tab's next
        // Chromium page would wake it and show the site it had before instead of `url`.
        ChromiumSleep.forget(self)
        interactionState = nil
        hadUserEdits = false
        self.url = url
        blockedCount = 0
        makeWebView(size: size)        // loads `url` (no saved state)
        notify(.url)
        if let controller = (NSApp.delegate as? AppDelegate)?.windows.first(where: { $0.model === owner }),
           controller.model.selectedTab === self {
            controller.showSelectedTab()
        }
    }

    /// A new Chromium page for this tab, with its saved history when it has one (nil: the engine couldn't make
    /// one; the tab uses WebKit).
    private func makeChromiumWebView() -> (view: ChromiumWebView, restored: Bool)? {
        let configuration = WebEngine.shared.makeChromiumConfiguration(isPrivate: isPrivate, group: owner?.privateGroup ?? .user)
        if let data = interactionState?.data, let state = ChromiumTabState.decode(data),
           let view = ChromiumWebView.make(configuration: configuration, isPrivate: isPrivate, restoring: state) {
            return (view, true)
        }
        return ChromiumWebView.make(configuration: configuration, isPrivate: isPrivate).map { ($0, false) }
    }

    /// The ad blocker's rules for `url`, right after its load went to WebKit. A site's first page in a run
    /// costs up to 18 ms of main thread (YouTube; x.com 7, most ~1), the run's first page ~25: done while
    /// the web content process starts, it delays neither the load call nor the navigation policy.
    /// Only a head start: TabWebDelegate prepares again for the URL the navigation and its response
    /// really have (redirects, the saved list's item). Same main-thread turn as the load, so always
    /// before those callbacks and never over what they set.
    private func prepareBlocker(for url: URL, in controller: WKUserContentController) {
        WebEngine.shared.blocker.prepareMainFrame(url: url, in: controller)
    }

    /// A tab opened in the background from a link (⌘-click, middle-click) starts loading
    /// now instead of when it is first selected. Its web view stays out of the window
    /// (hidden tabs run under WebKit's `.suspend` scheduling once loaded).
    func loadInBackground(size: NSSize) {
        guard webView == nil, let url, Self.isLoadable(url), !Self.needsAppLoad(url) else { return }
        makeWebView(size: size)
    }

    // MARK: First paint

    /// The web view laid out visible content (WebKit's first visually non-empty layout) since
    /// it was created.
    private var hasPainted = false
    /// …and that content reached the screen in a window.
    private(set) var hasBeenPresented = false
    private var presentationWaiters: [() -> Void] = []
    private var awaitingPresentation = false

    /// Calls `done` once the page has something on screen (or after `timeout`): the window
    /// keeps the previous view up until then instead of showing a blank page.
    func whenPresented(timeout: TimeInterval, _ done: @escaping @MainActor () -> Void) {
        guard !hasBeenPresented, let webView else { done(); return }
        var called = false
        let once: @MainActor () -> Void = { if !called { called = true; done() } }
        presentationWaiters.append(once)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { MainActor.assumeIsolated { once() } }
        if hasPainted { presentAfterNextUpdate(webView) }
    }

    /// One short-lived still per recently detached view. No disk storage, private
    /// pages, or waiting on the main thread for a web process that might be busy.
    private static let frames: NSCache<NSUUID, SwitchFrame> = {
        let cache = NSCache<NSUUID, SwitchFrame>()
        cache.countLimit = 6
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()
    /// What the page area looked like when the tab left the screen.
    final class SwitchFrame {
        let picture: SurfaceImage
        /// The page area's size then, in points.
        let size: CGSize
        init(picture: SurfaceImage, size: CGSize) { self.picture = picture; self.size = size }
    }
    private static var captures = 0
    private static var frameGeneration = 0
    private var frameKey: NSUUID?

    static func dropSwitchFrames() {
        frameGeneration += 1
        frames.removeAllObjects()
    }

    private func forgetFrame() {
        if let frameKey { Self.frames.removeObject(forKey: frameKey) }
        frameKey = nil
    }

    func rememberFrame() {
        guard !isPrivate, hasBeenPresented, !isLoading, !userNavigationPending,
              let webView, webView.window != nil, !webView.bounds.isEmpty,
              webView.fullscreenState == .notInFullscreen, !PageFullscreen.shared.isActive,
              Self.captures < 2 else { return }
        forgetFrame()
        let generation = Self.frameGeneration, key = NSUUID()
        frameKey = key
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = false
        let size = webView.bounds.size
        let scale = webView.window?.backingScaleFactor ?? 1
        config.snapshotWidth = NSNumber(value: Double(size.width * min(1, 1800 / (max(size.width, size.height) * scale))))
        Self.captures += 1
        webView.takeSnapshot(with: config) { [weak self, weak webView] image, _ in
            MainActor.assumeIsolated {
                Self.captures -= 1
                guard Self.frameGeneration == generation, let self, self.frameKey == key,
                      let webView, self.webView === webView,
                      webView.window == nil, let image,
                      let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
                // Made a surface here and off the main thread: as an image, the commit that shows
                // the tab again waited 10–20 ms for Core Animation's own copy of the pixels.
                DispatchQueue.global(qos: .userInitiated).async { [weak self, weak webView] in
                    guard let picture = SurfaceImage(cg) else { return }
                    DispatchQueue.main.async { [weak self, weak webView] in
                        MainActor.assumeIsolated {
                            guard Self.frameGeneration == generation, let self, self.frameKey == key,
                                  let webView, self.webView === webView, webView.window == nil else { return }
                            Self.frames.setObject(SwitchFrame(picture: picture, size: size), forKey: key, cost: picture.byteCount)
                        }
                    }
                }
            }
        }
    }

    func takeFrame() -> SwitchFrame? {
        defer { forgetFrame() }
        return frameKey.flatMap { Self.frames.object(forKey: $0) }
    }

    /// TabWebDelegate: WebKit's rendering milestones for this tab's page.
    func didReachRenderingProgress(_ events: UInt) {
        guard events & WebKitPrivate.firstVisuallyNonEmptyLayout != 0 else { return }
        if layoutAt == nil { layoutAt = Tab.awakeNow() }
        hasPainted = true
        if let controller = webView?.window?.windowController as? BrowserWindowController,
           let host = controller.chrome as? PageInkHost, host.inkTab === self {
            host.pageInk.painted(self)
        }
        if let webView { presentAfterNextUpdate(webView) }   // no-op while out of the window
    }

    /// The web view went on screen without waiting for it: once it has painted, it counts as presented.
    func didShowWithoutWaiting() {
        if hasPainted, !hasBeenPresented, let webView { presentAfterNextUpdate(webView) }
    }

    /// The main-frame load ended (finished or failed) without visible content: nothing
    /// better is coming, so stop waiting for it.
    func didEndMainFrameLoad() {
        loadEndedAt = Tab.awakeNow()
        guard let webView, !presentationWaiters.isEmpty else { return }
        presentAfterNextUpdate(webView)
    }

    private func presentAfterNextUpdate(_ webView: WKWebView) {
        guard !awaitingPresentation, webView.window != nil else { return }
        awaitingPresentation = true
        WebKitPrivate.doAfterNextPresentationUpdate(webView) { [weak self, weak webView] in
            guard let self else { return }
            self.awaitingPresentation = false
            guard let webView, webView === self.webView, webView.window != nil else { return }
            self.hasBeenPresented = true
            let waiters = self.presentationWaiters
            self.presentationWaiters.removeAll()
            for waiter in waiters { waiter() }
            if let controller = webView.window?.windowController as? BrowserWindowController,
               let host = controller.chrome as? PageInkHost, host.inkTab === self {
                host.pageInk.painted(self)
            }
        }
    }

    /// Frees the web view and its web content process; the tab stays in the
    /// strip and reloads its page and history when selected again.
    /// `evenIfAudible`: a tab woken ahead of time that nobody opened sleeps again whatever its page does, and
    /// the user's own Sleep Tab (or Vertical's close of a pinned tab) sleeps it whatever it plays.
    /// `automatic`: Kite's own idea (unused for long, memory running out). A Chromium page the engine finds busy
    /// (ChromiumSleep.sleepIfUnused) stays as it is, and so does the tab.
    func discard(evenIfAudible: Bool = false, automatic: Bool = false) {
        guard let webView, evenIfAudible || !isAudible else { return }
        if automatic, let view = webView as? ChromiumWebView, !view.kiteCommittedNothing {
            interactionStateDirty = true
            guard ChromiumSleep.sleepIfUnused(view) else { return }
        }
        dropParked()
        resetVideoInspection()
        isCompacted = false
        compactedAt = nil
        cachedInteractionState = nil
        interactionStateDirty = true
        // Put to sleep before its page committed (a tab woken ahead of time that the pointer left
        // at once): the web view's list holds only the spare's blank page, or nothing. Kept, it
        // would bring the tab back as about:blank; without it the tab loads its address again.
        let committedNothing = adoptedSpare || webView.kiteCommittedNothing
        interactionState = committedNothing ? nil : savedState(of: webView)
        adoptedSpare = false
        userNavigationPending = false
        userNavigation = nil
        PasswordManager.shared.webViewDidClose(webView)
        observations.removeAll()
        audioObserver = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        // A discarded Chromium tab would wake its last committed page. Before the first commit
        // that's about:blank, so let makeWebView load the tab's actual address instead.
        if committedNothing || !ChromiumSleep.sleep(webView, tab: self) { WebKitPrivate.closePage(webView) }
        WebProcessCache.pageSlept()
        self.webView = nil
        isLoading = false
        progress = 0
        // Its audio observer is gone with it: a page discarded while playing
        // (`evenIfAudible`) would keep its speaker icon forever.
        isAudible = false
        isInPictureInPicture = false
        editsSurviveNextCommit = hadUserEdits
        notify(.loading)
    }

    /// Releases everything when the tab closes.
    func close() {
        dropParked()
        resetVideoInspection()
        isCompacted = false
        compactedAt = nil
        cachedInteractionState = nil
        interactionStateDirty = false
        owner?.undoTabWillClose(self)
        if let webView { PasswordManager.shared.webViewDidClose(webView) }
        observations.removeAll()
        audioObserver = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView?.removeFromSuperview()
        if let webView { WebKitPrivate.closePage(webView) }   // undo reopens from `record`, never this view
        ChromiumSleep.forget(self)
        webView = nil
    }

    /// The spare web view's own blank page, back on screen because this tab's first load in it
    /// stopped before committing (cancelled, interrupted): never the tab's address, which stays.
    private func showsSparePage(_ url: URL) -> Bool {
        adoptedSpare && url.absoluteString == "about:blank"
    }

    private func observe(_ webView: WKWebView) {
        audioObserver = AudioObserver(webView: webView) { [weak self] playing in self?.isAudible = playing }
        if let chromium = webView as? ChromiumWebView {
            // A preloaded page changes owners. Rebind navigation, hover and popups along with audio.
            chromium.kiteTab = self
            chromium.onAddressChange = { [weak self, weak chromium] url in
                guard let self, let chromium, self.webView === chromium, self.needsEngineSwitch(for: url) else { return }
                chromium.stopLoading()
                DispatchQueue.main.async { [weak self, weak chromium] in
                    guard let self, let chromium, self.webView === chromium, chromium.url == url else { return }
                    self.switchEngine(to: url)
                }
            }
            // Chromium tabs report sound and picture in picture themselves (no WebKit SPI).
            audioObserver = nil
            isAudible = chromium.isAudible
            chromium.onAudioChanged = { [weak self, weak chromium] audible in
                guard let self, self.webView === chromium else { return }
                self.isAudible = audible
            }
            chromium.onPictureInPicture = { [weak self, weak chromium] active in
                guard let self, self.webView === chromium else { return }
                self.isInPictureInPicture = active
            }
        }
        observations = [
            webView.observe(\.title, options: .new) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self, let title = wv.title, !title.isEmpty || self.title.isEmpty else { return }
                    self.title = title
                    self.notify(.title)
                }
            },
            webView.observe(\.url, options: .new) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self, let url = wv.url, !self.showsSparePage(url) else { return }
                    if url.host != self.url?.host { self.favicon = nil }
                    self.url = url
                    // Not loading: a same-document navigation (pushState, #fragment) of the
                    // page on screen, so it is committed. A provisional load (WebKit already
                    // reports isLoading here) waits for didCommit.
                    if !wv.isLoading {
                        if Predict.mode.preloads || Preloader.instance != nil {
                            Preloader.sameDocumentNavigation(self, from: self.committedURL, to: url)
                        }
                        // A single-page app moved on (sent the message, saved the form): what was typed
                        // before is no longer unsaved.
                        if url != self.committedURL { self.hadUserEdits = false }
                        self.committedURL = url
                        self.interactionStateDirty = true
                    }
                    self.notify(.url)
                }
            },
            webView.observe(\.isLoading, options: .new) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isLoading = wv.isLoading
                    // Load over (finished, failed or stopped): the URL is the document's.
                    if !wv.isLoading, let url = wv.url, url != self.committedURL, self.committedURL != nil || !self.openedByPage,
                       !self.showsSparePage(url) {
                        self.committedURL = url
                        self.interactionStateDirty = true
                        self.notify(.url)
                    }
                    self.notify(.loading)
                }
            },
            webView.observe(\.estimatedProgress, options: .new) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.progress = wv.estimatedProgress
                    self.notify(.progress)
                }
            },
            webView.observe(\.canGoBack, options: .new) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.canGoBack = wv.canGoBack
                    self.notify(.navigation)
                }
            },
            webView.observe(\.canGoForward, options: .new) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.canGoForward = wv.canGoForward || self.parkedForward != nil
                    self.notify(.navigation)
                }
            },
            webView.observe(\.hasOnlySecureContent, options: .new) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.hasOnlySecureContent = wv.hasOnlySecureContent
                    self.notify(.security)
                }
            },
            webView.observe(\.serverTrust, options: .new) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.notify(.security) }
            },
        ]
    }

    #if DEBUG || KITE_BENCH
    /// BenchScenario (built in debug and bench builds): the page changed its title.
    func benchTitle(_ text: String) { title = text; notify(.title) }
    #endif

    func notify(_ field: Field) {
        owner?.tabDidChange(self, field)
    }

    // MARK: Navigation

    /// A kite:// page the app itself is loading (address bar, menus, bookmarks,
    /// restore): the one navigation to Kite's pages TabWebDelegate allows that a
    /// kite:// page didn't start. Web pages can't navigate to or frame them.
    private(set) var allowedInternalLoad: URL?

    /// Consumed by TabWebDelegate's navigation policy.
    func takeAllowedInternalLoad(_ url: URL) -> Bool {
        guard let allowed = allowedInternalLoad,
              let scheme = allowed.scheme?.lowercased(),
              scheme == url.scheme?.lowercased() else { return false }
        let matches: Bool
        switch scheme {
        case "file": matches = allowed.standardizedFileURL.path == url.standardizedFileURL.path
        case "data": matches = allowed.absoluteString == url.absoluteString
        default: matches = allowed.host?.lowercased() == url.host?.lowercased()
            && allowed.path == url.path && allowed.query == url.query
        }
        guard matches else { return false }
        allowedInternalLoad = nil
        return true
    }

    func clearAllowedInternalLoad() { allowedInternalLoad = nil }

    /// kite:// and file:// URLs: only loaded when the app asks (see allowedInternalLoad).
    static func isGuarded(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == InternalPages.scheme || scheme == "file"
    }

    /// Main-frame loads TabWebDelegate allows only for the app (see `allowedInternalLoad`):
    /// kite://, file:// and whole-page data: URLs.
    static func needsAppLoad(_ url: URL) -> Bool {
        isGuarded(url) || url.scheme?.lowercased() == "data"
    }

    /// URLs a tab never loads: javascript: would run in whatever page is showing
    /// (Kite's own pages included).
    static func isLoadable(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        return scheme != "javascript" && scheme != "vbscript"
    }

    /// `referrer`: the Referer header (Preloader: a link's page loaded ahead of time sends what the click would).
    func load(_ url: URL, referrer: String? = nil) {
        guard Self.isLoadable(url) else { return }
        if webView == nil { ChromiumSleep.forget(self) }
        // A new tab page opened something (Preloader: what to load for the next one).
        if isNewTabPage, !isPrivate, agentClient == nil, owner.map({ !$0.isAgentTab(self) }) ?? false, Predict.mode.learns {
            NewTabPredictor.shared.record(url)
            NavJournal.shared.expect(.newTab, tabID: id)
        }
        if needsEngineSwitch(for: url) { switchEngine(to: url, referrer: referrer); return }
        if adoptPreloadedPage(url, sameSite: true) != nil { return }
        if Self.needsAppLoad(url) { allowedInternalLoad = url }
        self.url = url
        blockedCount = 0
        if let webView {
            var request = URLRequest(url: url)
            if let referrer { request.setValue(referrer, forHTTPHeaderField: "Referer") }
            beginUserNavigation(webView.load(request))
            prepareBlocker(for: url, in: webView.configuration.userContentController)
        } else {
            interactionState = nil
            makeWebView()   // loads `url`
        }
        notify(.url)
    }

    func goBack() {
        // Chromium shows the reader page in the article's own history entry: Back returns to the article, as in WebKit.
        if let webView, webView.isChromium, ReaderMode.isActive(self) { ReaderMode.leave(self); return }
        if swapToParked(back: true) { return }
        if let navigation = webView?.goBack() { beginUserNavigation(navigation) }
    }
    func goForward() {
        if swapToParked(back: false) { return }
        if let navigation = webView?.goForward() { beginUserNavigation(navigation) }
    }
    /// History menus use the active engine's list, nearest entry first. Keeping
    /// the item or index lets repeated visits to the same URL stay distinct.
    struct HistoryItem {
        fileprivate enum Target {
            case webKit(WKBackForwardListItem)
            case chromium(Int)
        }
        let url: URL
        let title: String?
        fileprivate let target: Target
    }

    func historyItems(back: Bool) -> [HistoryItem] {
        guard let webView else { return [] }
        if let view = webView as? ChromiumWebView {
            let entries = view.navigationEntries
            guard let here = entries.firstIndex(where: \.current) else { return [] }
            let indices = back ? Array((0..<here).reversed()) : Array((here + 1)..<entries.count)
            return indices.map { HistoryItem(url: entries[$0].url, title: entries[$0].title, target: .chromium($0)) }
        }
        let list = webView.backForwardList
        let items = back ? Array(list.backList.reversed()) : list.forwardList
        return items.map { HistoryItem(url: $0.url, title: $0.title, target: .webKit($0)) }
    }

    func go(to item: HistoryItem) {
        switch item.target {
        case .webKit(let target):
            if target === webView?.backForwardList.backItem, swapToParked(back: true) { return }
            if let navigation = webView?.go(to: target) { beginUserNavigation(navigation) }
        case .chromium(let index):
            guard let view = webView as? ChromiumWebView else { return }
            let entries = view.navigationEntries
            guard entries.indices.contains(index), entries[index].url == item.url,
                  let here = entries.firstIndex(where: \.current), here != index else { return }
            view.go(offset: index - here)
        }
    }
    func reload(bypassCache: Bool = false) {
        guard let webView else {
            if interactionState != nil { _ = makeWebView() }
            else if let url { load(url) }
            return
        }
        // nil: nothing to reload, so nothing is pending.
        if let navigation = bypassCache ? webView.reloadFromOrigin() : webView.reload() { beginUserNavigation(navigation) }
    }

    /// A load the user (or the app) asked for is on its way: the address bar may show
    /// its URL before it commits.
    private func beginUserNavigation(_ navigation: WKNavigation?) {
        userNavigationPending = true
        userNavigation = navigation
    }
    func stop() { webView?.stopLoading() }

    /// Arc: a pinned tab that wandered off goes back to the URL it was pinned with.
    func resetToHome() { if let homeURL { load(homeURL) } }

    func setMuted(_ muted: Bool) {
        if muted != isMuted { owner?.undoNote(muted ? "Mute Tab" : "Unmute Tab") }
        isMuted = muted
        if let webView { WebKitPrivate.setPageMuted(webView, muted) }
        notify(.audio)
    }

    // Internal hooks for the delegate.
    /// A main-frame navigation became provisional. If it isn't the pending user load,
    /// the page started it and it replaced the user's (a script navigating right after
    /// Reload, Back or a typed URL): the address bar must not show that URL over the
    /// page still on screen, so it goes back to the committed one.
    func didStartMainFrameNavigation(_ navigation: WKNavigation? = nil) {
        forgetFrame()
        blockedCount = 0
        loadStartedAt = Tab.awakeNow()
        layoutAt = nil
        loadEndedAt = nil
        guard userNavigationPending, let navigation, let expected = userNavigation, navigation !== expected else { return }
        userNavigationPending = false
        userNavigation = nil
        notify(.url)
    }
    func didCommit() {
        ((webView?.window?.windowController as? BrowserWindowController)?.chrome as? PageInkHost)?.pageInk.committed(self)
        Preconnect.documentChanged(in: webView)
        dropStaleParked()
        resetVideoInspection()
        if VideoDownloadPrefs.enabled { videoInspection.prepareWatchPage(in: self) }
        lastCommit = Date()
        if !Preloader.isWoken(self) { lastActive = lastCommit }   // woken ahead of time: the user wasn't there
        showsFormResult = pendingLoadIsPOST
        showsPDF = pendingMainFrameMIMEType?.lowercased() == "application/pdf"
        pendingMainFrameMIMEType = nil
        // A new document: nothing typed into it yet, unless it is the page a sleep took away coming back.
        hadUserEdits = editsSurviveNextCommit
        editsSurviveNextCommit = false
        backForwardCacheCleared = false
        interactionStateDirty = true
        if adoptedSpare, let webView, webView.url?.absoluteString != "about:blank" {
            adoptedSpare = false
            WebKitPrivate.clearBackForwardList(webView)   // keeps the page on screen
        }
        let changed = committedURL != webView?.url || userNavigationPending
        // The navigation journal (Net D): not for a tab woken ahead of time (nobody went there).
        if !Preloader.isWoken(self), let owner, NavJournal.mayRecord(tab: self, in: owner) {
            NavJournal.shared.record(url: webView?.url, previousURL: committedURL, tabID: id, preloaded: adoptedBeforeCommit)
        }
        adoptedBeforeCommit = false
        committedURL = webView?.url
        userNavigationPending = false
        userNavigation = nil
        if changed { notify(.url) }
        notify(.security)
        if let webView {
            let zoom = SiteSettings.shared.zoom(for: webView.url?.host, isPrivate: isPrivate)
            if webView.pageZoom != zoom { webView.pageZoom = zoom }
        }
    }

    /// The main-frame navigation failed before committing (or was cancelled, e.g.
    /// it became a download): the address bar goes back to the page on screen.
    func didFailProvisionalNavigation(_ navigation: WKNavigation? = nil) {
        guard userNavigationPending else { return }
        // A page navigation that the user's load cancelled fails here too: the user's
        // load is still pending.
        if let navigation, let expected = userNavigation, navigation !== expected { return }
        userNavigationPending = false
        userNavigation = nil
        if committedURL != nil { notify(.url) }
    }

    /// TabWebDelegate: a click on a link in this tab's page goes to `url`. True when a page the
    /// Preloader loaded for it is taken over instead (the click's own navigation is then cancelled).
    func adoptPreloadedLink(_ url: URL) -> Bool {
        guard webView != nil, Self.isLoadable(url) else { return false }
        return adoptPreloadedPage(url) != nil
    }

    /// Predictive preloading: takes over the web view of the hidden page the Preloader loaded
    /// `url` in for this tab (Predict/Preloader.swift decides), loaded or still loading,
    /// instead of loading `url`, with the state its hidden tab reached: the tab is then as if
    /// it had loaded the page itself (its first layout done, never presented in a window).
    ///
    /// `sameSite` (a load the user asked for, not a link): the address bar's hidden page of
    /// another address on the same site also qualifies. The tab then takes it on to `url` in that
    /// web view (its process already runs the site, with its connections and caches), replacing
    /// the guessed page so it is neither in Back nor in history.
    private func adoptPreloadedPage(_ url: URL, sameSite: Bool = false) -> WKWebView? {
        guard let host = Preloader.hostToAdopt(url, by: self, sameSite: sameSite), let page = host.webView else { return nil }
        let retarget = Preloader.pageURL(of: host).map { !Preloader.sameTarget($0, url) } ?? false
        let previous = webView   // case (2): the page this tab showed; the window drops it when the new one is up
        let carried = Preloader.carriedItem(of: host)
        dropParked()
        if let previous {
            if let carried, mayPark(previous) { park(previous, anchor: carried, forward: false) } else { release(previous) }
        }
        host.observations.removeAll()
        host.audioObserver = nil
        host.webView = nil
        loadStartedAt = host.loadStartedAt
        layoutAt = host.layoutAt
        loadEndedAt = host.loadEndedAt
        adoptedBeforeCommit = host.committedURL == nil
        webView = page
        page.navigationDelegate = delegate
        page.uiDelegate = delegate
        (self.url, title, committedURL, isLoading, progress) = (host.url, host.title, host.committedURL, page.isLoading, page.estimatedProgress)
        if let current = page.title, !current.isEmpty { title = current }   // the page's own, whatever the host tab last heard
        (canGoBack, canGoForward, hasOnlySecureContent) = (page.canGoBack, page.canGoForward, page.hasOnlySecureContent)
        (userNavigationPending, userNavigation, hasPainted, hasBeenPresented, awaitingPresentation) = (host.userNavigationPending, host.userNavigation, host.hasPainted, false, false)
        (interactionState, allowedInternalLoad, lastCommit, backForwardCacheCleared, memoryReleased) = (nil, nil, host.lastCommit, false, false)
        isCompacted = false
        compactedAt = nil
        cachedInteractionState = nil
        interactionStateDirty = true
        // A back/forward list carried for another tab leaves at the first commit, as the spare's about:blank does.
        adoptedSpare = previous == nil && committedURL == nil
        (favicon, isAudible) = (host.favicon, false)
        (pendingLoadIsPOST, showsFormResult) = (host.pendingLoadIsPOST, host.showsFormResult)
        observe(page)
        Preloader.didAdopt(page, from: host, by: self, replacing: previous, retarget: retarget)
        if retarget { continueAdopted(page, to: url) }
        return page
    }

    /// A same-site page taken over goes on to the address the user opened: a page that never
    /// committed simply loads it (nothing of the guess is in the list); a committed one replaces
    /// itself (`location.replace`, so Back skips it), or loads it if the script cannot run.
    private func continueAdopted(_ page: WKWebView, to url: URL) {
        self.url = url
        blockedCount = 0
        prepareBlocker(for: url, in: page.configuration.userContentController)
        guard committedURL != nil else {
            page.stopLoading()
            beginUserNavigation(page.load(URLRequest(url: url)))
            notify(.url)
            return
        }
        userNavigationPending = true
        userNavigation = nil
        let script = "location.replace(\(Preloader.jsString(url.absoluteString)))"
        page.evaluateJavaScript(script, in: nil, in: FeatureWorld.world) { [weak self, weak page] result in
            guard case .failure = result, let self, let page, self.webView === page else { return }
            self.beginUserNavigation(page.load(URLRequest(url: url)))
        }
        notify(.url)
    }

    // MARK: Back to the page before a preloaded one

    /// The page this tab showed before it took over a page loaded ahead of time (case 2 of
    /// Predict/Preloader), kept a while so Back to it is instant: a web view's back/forward cache
    /// does not cross web views, so Back would otherwise reload it. After Back, the page it came
    /// back from is kept the same way for Forward. Muted, its media held, out of every window
    /// (WebKit suspends it); anything it tries (a navigation, a dialog, a popup) drops it.
    @MainActor
    final class Parked: NSObject, WKNavigationDelegate {
        let webView: WKWebView
        /// Back: the current web view's back item must be this (its copy of the parked page).
        /// Forward: the current web view's current item must be this.
        weak var anchor: WKBackForwardListItem?
        weak var tab: Tab?
        var uiGuard: PreloaderGuard?
        var expiry: DispatchWorkItem?

        init(webView: WKWebView, anchor: WKBackForwardListItem, tab: Tab) {
            self.webView = webView
            self.anchor = anchor
            self.tab = tab
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            decisionHandler(.cancel)
            if action.targetFrame?.isMainFrame ?? true { tab?.dropParked(self) }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { tab?.dropParked(self) }
    }

    private var parkedBack: Parked?
    private(set) var parkedForward: Parked?
    /// Tabs holding a parked page, oldest first (at most `parkLimit` in the app).
    private static var parkingTabs: [WeakTab] = []
    static var parkLimit: Int { max(1, Preloader.Timings.memoryBudget / 2) }
    static var parkTime: TimeInterval = 120

    final class WeakTab {
        weak var tab: Tab?
        init(_ tab: Tab) { self.tab = tab }
    }

    /// Is there a page kept for Back (self-tests)?
    var hasParkedBack: Bool { parkedBack != nil }

    /// A page may be kept: loaded, nothing ahead of it in its list (Forward from it would be
    /// ambiguous), not the answer to a submitted form, and preloading still allowed.
    private func mayPark(_ view: WKWebView) -> Bool {
        !view.isLoading && view.backForwardList.forwardList.isEmpty && !showsFormResult && Predict.allowed
            && view.fullscreenState == .notInFullscreen && !DevTools.isInspectorOpen(view) && !AgentHooks.isControlled(view)
    }

    /// Lets go of a web view this tab no longer shows (the window removes it once the next one is up).
    private func release(_ view: WKWebView) {
        PasswordManager.shared.webViewDidClose(view)
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        // A Chromium page lives in the engine until closed: once the window took it away (it covers the page that
        // replaced it until that one is on screen).
        if let chromium = view as? ChromiumWebView { ChromiumPreload.closeWhenOffScreen(chromium) }
    }

    private func park(_ view: WKWebView, anchor: WKBackForwardListItem, forward: Bool) {
        PasswordManager.shared.webViewDidClose(view)
        let parked = Parked(webView: view, anchor: anchor, tab: self)
        let uiGuard = PreloaderGuard { [weak self, weak parked] _ in if let parked { self?.dropParked(parked) } }
        parked.uiGuard = uiGuard
        view.navigationDelegate = parked
        view.uiDelegate = uiGuard
        WebKitPrivate.setPageMuted(view, true)
        view.setAllMediaPlaybackSuspended(true)
        let work = DispatchWorkItem { [weak self, weak parked] in
            MainActor.assumeIsolated { if let parked { self?.dropParked(parked) } }
        }
        parked.expiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.parkTime, execute: work)
        if forward { parkedForward = parked } else { parkedBack = parked }
        Self.parkingTabs.removeAll { $0.tab == nil || $0.tab === self }
        Self.parkingTabs.append(WeakTab(self))
        while Self.parkingTabs.count > Self.parkLimit { Self.parkingTabs.removeFirst().tab?.dropParked() }
    }

    /// Drops `parked` (or both kept pages): the web view and its process go.
    func dropParked(_ parked: Parked? = nil) {
        for kept in [parkedBack, parkedForward].compactMap({ $0 }) where parked == nil || kept === parked {
            if kept === parkedBack { parkedBack = nil } else { parkedForward = nil }
            kept.expiry?.cancel()
            kept.webView.navigationDelegate = nil
            kept.webView.uiDelegate = nil
            kept.webView.stopLoading()
            kept.webView.removeFromSuperview()
            WebKitPrivate.closePage(kept.webView)
        }
        if parkedBack == nil, parkedForward == nil { Self.parkingTabs.removeAll { $0.tab == nil || $0.tab === self } }
        if parkedForward == nil, let webView, canGoForward != webView.canGoForward {
            canGoForward = webView.canGoForward
            notify(.navigation)
        }
    }

    /// Every tab's kept pages (memory pressure).
    static func dropAllParked() {
        for entry in parkingTabs { entry.tab?.dropParked() }
        parkingTabs.removeAll()
    }

    /// A commit in the page on screen: a kept page it can no longer go back or forward to goes.
    private func dropStaleParked() {
        let list = webView?.backForwardList
        if let parked = parkedBack, list?.backItem !== parked.anchor || parked.anchor == nil { dropParked(parked) }
        if let parked = parkedForward, list?.currentItem !== parked.anchor || parked.anchor == nil { dropParked(parked) }
    }

    /// Back (or Forward) to the kept page: the tab shows that web view again, as it was, and keeps
    /// the one it leaves for the other direction. False when there is none or it no longer fits.
    private func swapToParked(back: Bool) -> Bool {
        guard let current = webView, let parked = back ? parkedBack : parkedForward else { return false }
        let list = current.backForwardList
        let fits = back ? (list.backItem != nil && list.backItem === parked.anchor)
            : (list.currentItem === parked.anchor && list.forwardList.isEmpty)
        guard fits, current.fullscreenState == .notInFullscreen, !DevTools.isInspectorOpen(current),
              !AgentHooks.isControlled(current) else {
            dropParked(parked)
            return false
        }
        if back { parkedBack = nil } else { parkedForward = nil }
        parked.expiry?.cancel()
        let restored = parked.webView
        dropParked()   // the other direction's page belongs to the list being left
        // The page left behind is kept for the way back: Forward after Back, Back after Forward.
        let anchor = back ? restored.backForwardList.currentItem : restored.backForwardList.backItem
        if let anchor, mayPark(current) { park(current, anchor: anchor, forward: back) } else { release(current) }
        show(restored)
        return true
    }

    /// The tab shows `view` (a kept page) again with its state, as a load of its own would leave it.
    private func show(_ view: WKWebView) {
        observations.removeAll()
        audioObserver = nil
        webView = view
        cachedInteractionState = nil
        interactionStateDirty = true
        view.navigationDelegate = delegate
        view.uiDelegate = delegate
        WebKitPrivate.setPageMuted(view, isMuted || Tab.mutesAllPages || Bench.enabled)
        view.setAllMediaPlaybackSuspended(false)
        (url, committedURL, isLoading, progress) = (view.url, view.url, view.isLoading, view.estimatedProgress)
        if let current = view.title, !current.isEmpty { title = current }
        (canGoBack, canGoForward, hasOnlySecureContent) = (view.canGoBack, view.canGoForward || parkedForward != nil, view.hasOnlySecureContent)
        (userNavigationPending, userNavigation, hasPainted, hasBeenPresented, awaitingPresentation) = (false, nil, true, false, false)
        (interactionState, allowedInternalLoad, backForwardCacheCleared, memoryReleased, adoptedSpare) = (nil, nil, false, false, false)
        (pendingLoadIsPOST, showsFormResult, isAudible, favicon) = (false, false, false, nil)
        blockedCount = WebEngine.shared.blocker.blockedCount(for: view)
        observe(view)
        resetVideoInspection()
        if VideoDownloadPrefs.enabled { videoInspection.prepareWatchPage(in: self) }
        if !isPrivate, let url = view.url { HistoryStore.shared.recordVisit(url: url, title: view.title ?? "") }
        FaviconStore.shared.load(for: self, webView: view)
        Features.didCommit(view, tab: self, navigation: nil)
        Features.didFinish(view, tab: self)
        PasswordManager.shared.webViewDidAdopt(view)
        for field: Tab.Field in [.url, .title, .loading, .progress, .navigation, .security, .audio] { notify(field) }
        if let model = owner, model.selectedTab === self {
            (NSApp.delegate as? AppDelegate)?.windows.first { $0.model === model }?.showSelectedTab()
        }
    }

    #if DEBUG
    /// Self-tests: drive the loading state without a network load.
    func setLoadingForTesting(_ loading: Bool) {
        isLoading = loading
        notify(.loading)
    }
    #endif

    /// Resumes a Tier-1 compacted tab's WebContent process ahead of a click (prewarmed) or on switch.
    func resumeIfCompacted(prewarmed: Bool) {
        guard isCompacted else { return }
        let start = CACurrentMediaTime()
        isCompacted = false
        compactedAt = nil
        memoryReleased = false
        guard let webView else { return }
        WebKitPrivate.resumeCompactedProcess(webView)
        if !Preloader.isWoken(self) {
            webView.setAllMediaPlaybackSuspended(false)
        }
        if let pid = TaskManager.webProcessID(webView) {
            TabLifecycle.shared.didResumeCompacted(pid: pid)
        }
        let ms = (CACurrentMediaTime() - start) * 1000
        HealthMonitor.shared.recordCompactedWake(prewarmed: prewarmed, durationMs: ms)
    }

    /// Snapshot of what the session file stores.
    /// Uses a per-tab cached `interactionState` during periodic background saves so
    /// background title/URL ticks never stall the main thread archiving dozens of live tabs.
    var record: TabRecord {
        recordSnapshot(refreshAll: Self.recordsLiveState)
    }
    /// While the session is saved at quit: `record` asks WebKit for the live list (the cache misses
    /// what changed since the last navigation, such as how far the page was scrolled).
    static var recordsLiveState = false

    private func savedState(of webView: WKWebView) -> TabState? {
        // A quit or a refused discard must also resume the link, keeping Back.
        if adoptedBeforeCommit, committedURL == nil, let url, let view = webView as? ChromiumWebView {
            let entries = view.navigationEntries
            if let current = entries.firstIndex(where: \.current) {
                var history = Array(entries.prefix(current + 1))
                history[current].current = false
                history.append((url, "", true))
                return TabState(ChromiumTabState.encode(entries: history))
            }
        }
        return TabState(webView.interactionState)
    }

    func recordSnapshot(refreshAll: Bool) -> TabRecord {
        let state: TabState?
        if let webView, adoptedSpare || webView.kiteCommittedNothing {
            state = nil   // nothing of its own committed yet (see `discard`): restored from `url`
        } else if let webView {
            if refreshAll || interactionStateDirty || cachedInteractionState == nil {
                cachedInteractionState = savedState(of: webView)
                interactionStateDirty = false
            }
            state = cachedInteractionState
        } else {
            state = interactionState
        }
        return TabRecord(id: id, kind: kind, url: url ?? webView?.url, homeURL: homeURL, title: title,
                         state: state, lastActive: lastActive,
                         folderID: folderID,
                         groupID: groupID,
                         visits: visitScore > 0.05 ? visits : nil,
                         bgeSmallV1: isPrivate ? nil : searchVector?.withUnsafeBytes { Data($0) },
                         searchDescription: isPrivate ? nil : searchDescription,
                         customTitle: customTitle)
    }

    /// `isPrivate`: the window's (⌘⇧T in a private window reopens a private tab;
    /// session restore only ever has normal windows).
    convenience init(record: TabRecord, isPrivate: Bool = false) {
        self.init(id: record.id, url: record.url, title: record.title, kind: record.kind, isPrivate: isPrivate)
        homeURL = record.homeURL
        interactionState = record.state
        if !isPrivate, let data = record.bgeSmallV1, data.count == 384 * MemoryLayout<Float>.size {
            var vector = [Float](repeating: 0, count: 384)
            _ = vector.withUnsafeMutableBytes { data.copyBytes(to: $0) }
            if vector.allSatisfy({ $0.isFinite }) { searchVector = vector }
        }
        if !isPrivate { searchDescription = record.searchDescription }
        if let date = record.lastActive { lastActive = date }
        folderID = record.folderID
        groupID = record.groupID
        customTitle = record.customTitle
        if let visits = record.visits { visitScore = visits }   // decays from now: Kite closed is not time away
    }
}

/// WKWebView with the context-menu and hover hooks the app needs.
class KiteWebView: WKWebView {
    override var acceptsFirstResponder: Bool { true }

    /// A fast click can take over a preload before its first document exists. Keep the
    /// storage script through that navigation, then remove it so a sign-out stays cleared.
    var initialSessionScript: WKUserScript?

    func clearInitialSessionScript() {
        guard let script = initialSessionScript else { return }
        initialSessionScript = nil
        let contents = configuration.userContentController
        let others = contents.userScripts.filter { $0 !== script && $0.source != script.source }
        contents.removeAllUserScripts()
        for other in others { contents.addUserScript(other) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        AdaptiveFrameRate.didMoveToWindow(self)
        EdgeFullScreen.webViewDidMoveToWindow(self)
        if window != nil {
            LinkNet.pageShown(self)
            (uiDelegate as? TabWebDelegate)?.didEnterWindow()
        }
    }

    /// The drag over the page, when the page gets only its files (a screenshot's thumbnail; FileDrop).
    private var fileDrop: FileDrop?

    private func endFileDrop() {
        fileDrop?.end(dropped: false)
        fileDrop = nil
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        endFileDrop()
        fileDrop = FileDrop(sender)
        return super.draggingEntered(fileDrop ?? sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { super.draggingUpdated(fileDrop ?? sender) }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        super.draggingExited(fileDrop ?? sender)
        endFileDrop()
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { super.prepareForDragOperation(fileDrop ?? sender) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let drop = fileDrop else { return super.performDragOperation(sender) }
        fileDrop = nil
        // The page reads the drop's pasteboard a moment later.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { drop.end(dropped: true) }
        return super.performDragOperation(drop)
    }

    /// Click-through, as in Chrome and Brave: the click that brings the window or Kite to the
    /// front also reaches the page (a link opens, a video pauses, Docs places the caret).
    /// WKWebView accepts it only for a possible drag of the selection (Safari's behavior).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Predictive preloading: the button goes down on a link (left or middle; ⌥ downloads it, ⌃
    /// opens the menu; ⇧ opens a Peek and ⌘⌥ a little window, which take the page over too), before the page sees the event: its page starts loading now, and the
    /// click a moment later takes it over (Predict/Preloader).
    override func mouseDown(with event: NSEvent) {
        lastPress = event.timestamp
        pressedLink(event)
        super.mouseDown(with: event)
    }

    /// The last click on the page (seconds since startup, as in NSEvent; ScriptPrint).
    private(set) var lastPress: TimeInterval = 0

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { pressedLink(event) }
        super.otherMouseDown(with: event)
    }

    private func pressedLink(_ event: NSEvent) {
        // ⌥ alone downloads the link; ⌘⌥ opens it in a little window, which takes the page over.
        let flags = event.modifierFlags
        guard !flags.contains(.control), !flags.contains(.option) || flags.contains(.command), event.clickCount == 1,
              Predict.mode.preloads, let tab = Features.tab(for: self), let link = tab.preloadableLink else { return }
        Preloader.shared.pressLink(link, in: self, of: tab)
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        Features.willOpenMenu(menu, webView: self, event: event)
    }

    /// Browser shortcuts the page never sees (Chromium's reserved accelerators): WebKit
    /// would send every ⌘/⌃ shortcut to the page first and act only once its main thread
    /// declines it — tens to hundreds of ms on a busy page — and a page could swallow
    /// them (⌃Tab moved focus into the address bar instead of switching tabs). Declining
    /// here hands them straight to the menu bar.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if Self.isReservedShortcut(event) { return false }
        return super.performKeyEquivalent(with: event)
    }

    private static let reservedActions: Set<Selector> = [
        #selector(BrowserWindowController.newTab(_:)), #selector(AppDelegate.newWindow(_:)),
        #selector(AppDelegate.newPrivateWindow(_:)), #selector(BrowserWindowController.reopenClosedTab(_:)),
        #selector(BrowserWindowController.closeTab(_:)), #selector(NSWindow.performClose(_:)),
        #selector(NSApplication.terminate(_:)), #selector(BrowserWindowController.selectTabNumber(_:)),
        #selector(BrowserWindowController.nextTab(_:)), #selector(BrowserWindowController.previousTab(_:)),
        #selector(BrowserWindowController.showRecentTabs(_:)),
    ]

    /// The event is the current shortcut (main menu) of one of `reservedActions`.
    static func isReservedShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, !event.modifierFlags.intersection([.command, .control]).isEmpty,
              let key = event.charactersIgnoringModifiers?.lowercased(), !key.isEmpty else { return false }
        let relevant: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        let modifiers = event.modifierFlags.intersection(relevant)
        func matches(_ item: NSMenuItem) -> Bool {
            let equivalent = item.keyEquivalent
            guard equivalent.lowercased() == key else { return false }
            var wanted = item.keyEquivalentModifierMask.intersection(relevant)
            if equivalent != equivalent.lowercased() { wanted.insert(.shift) }   // "T" means ⇧
            var pressed = modifiers
            // Shifted symbols ("}", "+"): the character already says ⇧.
            if let scalar = equivalent.unicodeScalars.first, scalar.isASCII, CharacterSet.punctuationCharacters.union(.symbols).contains(scalar) {
                wanted.remove(.shift)
                pressed.remove(.shift)
            }
            return wanted == pressed
        }
        func search(_ menu: NSMenu?) -> Bool {
            for item in menu?.items ?? [] {
                if let action = item.action, reservedActions.contains(action), matches(item) { return true }
                if item.hasSubmenu, search(item.submenu) { return true }
            }
            return false
        }
        return search(NSApp.mainMenu)
    }
}

/// Watches WebKit's KVO-compliant `_isPlayingAudio` for the tab audio indicator.
private final class AudioObserver: NSObject {
    private weak var webView: WKWebView?
    private let handler: @MainActor (Bool) -> Void
    private static let key = "_isPlayingAudio"

    @MainActor
    init?(webView: WKWebView, handler: @escaping @MainActor (Bool) -> Void) {
        guard webView.responds(to: NSSelectorFromString(Self.key)) else { return nil }
        self.webView = webView
        self.handler = handler
        super.init()
        webView.addObserver(self, forKeyPath: Self.key, options: [.new], context: nil)
    }

    deinit { webView?.removeObserver(self, forKeyPath: Self.key) }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        let playing = (change?[.newKey] as? Bool) ?? false
        MainActor.assumeIsolated { handler(playing) }
    }
}
