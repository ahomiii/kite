import AppKit
import WebKit

/// Builds web view configurations. Everything that can be shared is shared
/// (data store, preferences, compiled content rules); only the user content
/// controller is per tab, because the ad blocker sets per-navigation scripts.
@MainActor
final class WebEngine {
    static let shared = WebEngine()

    let blocker = BlockerBridge()

    /// WebKit sizes its caches by the app's "cache model", and a WKWebView app gets
    /// the document-browser one: a 75 MB HTTP disk cache, so a day of browsing evicts the
    /// scripts, styles and images of the sites you revisit and they come over the network
    /// again. Safari runs the primary-web-browser model (1 GB disk cache; a web process's
    /// memory cache keeps dead resources up to 64 MB instead of 24 MB, but drops their
    /// decoded data after 60 s). `WKContextSetCacheModel` is exported C SPI; the setting is
    /// global (every process pool), so it is set once, with the first configuration.
    private static var cacheModelSet = false
    private static func useWebBrowserCacheModel(_ pool: WKProcessPool) {
        guard !cacheModelSet else { return }
        cacheModelSet = true
        if Bench.enabled, LaunchArguments.bool("KiteBenchDocumentCacheModel") { return }
        typealias SetCacheModel = @convention(c) (UnsafeRawPointer, UInt32) -> Void
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "WKContextSetCacheModel") else { return }
        // WKContextRef is the WKProcessPool object itself. 2 = kWKCacheModelPrimaryWebBrowser.
        unsafeBitCast(symbol, to: SetCacheModel.self)(Unmanaged.passUnretained(pool).toOpaque(), 2)
    }

    /// Ephemeral stores of private windows, one per group, created with the group's
    /// first private tab and dropped when its last private window closes (so a new
    /// private window starts with no cookies, like Safari and Chrome). Agents'
    /// private windows never share the user's.
    private var privateStores: [PrivateGroup: WKWebsiteDataStore] = [:]

    func privateStore(_ group: PrivateGroup) -> WKWebsiteDataStore {
        if let store = privateStores[group] { return store }
        let store = WKWebsiteDataStore.nonPersistent()
        privateStores[group] = store
        return store
    }

    /// After a window closed: forgets the store of every group without a private window left.
    func privateWindowsChanged(open models: [BrowserModel]) {
        for group in privateStores.keys where !models.contains(where: { $0.isPrivate && $0.privateGroup == group }) {
            privateStores[group] = nil
            DownloadManager.shared.forgetPrivate(group: group)
        }
        // Shields, zoom, and TLS choices made in private windows last as long as they do.
        if !models.contains(where: \.isPrivate) {
            blocker.clearSessionOverrides()
            SiteSettings.shared.forgetPrivate()
            CertificateExceptions.forgetPrivate()
            HTTPSFirst.forgetPrivate()
        }
    }

    /// The data store web views of a window with these settings use.
    func dataStore(isPrivate: Bool, group: PrivateGroup = .user) -> WKWebsiteDataStore {
        isPrivate ? privateStore(group) : (Bench.dataStore ?? Profiles.dataStore)
    }

    /// Which private group an (alive) ephemeral store belongs to; nil for persistent stores.
    func privateGroup(of store: WKWebsiteDataStore?) -> PrivateGroup? {
        guard let store else { return nil }
        return privateStores.first { $0.value === store }?.key
    }

    // MARK: Spare web view

    /// One web view whose web content process is already running (about:blank loaded),
    /// for the next tab of a normal window: WebKit launches a page's process only at
    /// its first load, which costs 60–230 ms; a spare's process is reused for the real
    /// navigation (measured: commit ~5 ms) and about:blank leaves no back-list entry.
    /// Prepared on typing, a sleeping-tab hover, or opening a new-tab command bar
    /// in Performance mode. An idle new tab page costs no process. At most one,
    /// never for private windows, dropped after 60 s or on memory pressure.
    private var spare: KiteWebView?
    private var spareExpiry: DispatchWorkItem?
    private var sparePending: DispatchWorkItem?
    /// Bench A/B switch (KITE_BENCH_SPARE=0); always on otherwise.
    private let spareEnabled = !Bench.enabled || ProcessInfo.processInfo.environment["KITE_BENCH_SPARE"] != "0"

    /// The user is about to open a page in a new tab of `model`'s window.
    func prepareSpareWebView(for model: BrowserModel?) {
        guard spareEnabled, model?.isPrivate == false else { return }
        // Chromium: its spare tab (ChromiumPreload). Only Automatic mode still opens pages in WebKit (streaming
        // sites, Kite's own pages) often enough for a WebKit spare too.
        if EngineMode.running != .webkit { ChromiumPreload.prepareSpare() }
        guard EngineMode.running != .chromium, spare == nil, sparePending == nil else { return }
        // Let the bar draw first. A faster navigation or pressure cancels the work.
        let pending = DispatchWorkItem { [self] in
            sparePending = nil
            let webView = KiteWebView(frame: .zero, configuration: makeConfiguration(isPrivate: false))
            webView.load(URLRequest(url: URL(string: "about:blank")!))
            spare = webView
            let expiry = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.dropSpareWebView() } }
            spareExpiry = expiry
            DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: expiry)
        }
        sparePending = pending
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03, execute: pending)
    }

    /// The spare, for a new tab's first web view (nil for private windows or none ready).
    func takeSpareWebView(isPrivate: Bool) -> KiteWebView? {
        guard !isPrivate else { return nil }
        sparePending?.cancel()
        sparePending = nil
        let webView = spare
        spare = nil
        spareExpiry?.cancel()
        spareExpiry = nil
        return webView
    }

    /// The spare, kept, as the session to warm connections in (Preconnect on a new tab page).
    func spareWebViewForHints(isPrivate: Bool) -> WKWebView? { isPrivate ? nil : spare }

    func dropSpareWebView() {
        ChromiumPreload.dropSpare()
        if let spare = takeSpareWebView(isPrivate: false) { WebKitPrivate.closePage(spare) }
    }

    #if DEBUG
    var hasSpareWebView: Bool { spare != nil }

    /// `WKContextGetCacheModel` (self-tests): 2 = primary web browser.
    static var cacheModel: UInt32? {
        typealias GetCacheModel = @convention(c) (UnsafeRawPointer) -> UInt32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "WKContextGetCacheModel") else { return nil }
        return unsafeBitCast(symbol, to: GetCacheModel.self)(Unmanaged.passUnretained(WKProcessPool()).toOpaque())
    }
    #endif


    /// Safari's user agent token, with the installed Safari's exact version: without
    /// it many sites serve a degraded page (or no 4K/HDR) to WKWebView. See MediaCompat.
    static var applicationName: String { MediaCompat.applicationName }

    /// One process pool for every web view (Safari's model). A configuration without one
    /// gets a pool of its own, and each new pool re-lists every user-installed font for its
    /// first web content process (a synchronous font-server call) and builds WebKit's
    /// defaults again: ~25 ms of main thread for every tab's first page, before it can show.
    /// Data stores (private windows) stay per configuration. Its settings: `makeProcessPool`.
    private let processPool = WebEngine.makeProcessPool()

    /// The shared pool, built from an explicit `_WKProcessPoolConfiguration` (SPI; `WKProcessPool()`
    /// is exactly `_initWithConfiguration:` with a default one) with two changes from WebKit's
    /// defaults:
    /// - `suspendsWebProcessesAggressivelyOnMemoryPressure`: once macOS reports memory pressure,
    ///   a page that left the screen suspends after 10 s instead of 4 min (for the next 8 min),
    ///   and WebKit runs its own suspension memory release on it. Nothing changes without pressure.
    /// - `usesWebProcessCache` (`WebProcessCache`, see there): only with `-KiteProcessCache YES`.
    /// Falls back to `WKProcessPool()` if WebKit lacks the SPI.
    private static func makeProcessPool() -> WKProcessPool {
        guard let configurationClass = NSClassFromString("_WKProcessPoolConfiguration") as? NSObject.Type,
              let make = class_getClassMethod(WKProcessPool.self, NSSelectorFromString("_processPoolWithConfiguration:"))
        else { return WKProcessPool() }
        let configuration = configurationClass.init()
        if aggressiveSuspension, configuration.responds(to: NSSelectorFromString("setSuspendsWebProcessesAggressivelyOnMemoryPressure:")) {
            configuration.setValue(true, forKey: "suspendsWebProcessesAggressivelyOnMemoryPressure")
        }
        if WebProcessCache.enabled, configuration.responds(to: NSSelectorFromString("setUsesWebProcessCache:")) {
            configuration.setValue(true, forKey: "usesWebProcessCache")
        }
        typealias Make = @convention(c) (AnyClass, Selector, AnyObject) -> Unmanaged<WKProcessPool>
        let pool = unsafeBitCast(method_getImplementation(make), to: Make.self)(
            WKProcessPool.self, NSSelectorFromString("_processPoolWithConfiguration:"), configuration).takeUnretainedValue()
        WebProcessCache.configure(pool)
        return pool
    }

    /// `-KiteAggressiveSuspension NO` (A/B): WebKit's default (4 min) also under memory pressure.
    private static let aggressiveSuspension = LaunchArguments.string("KiteAggressiveSuspension").map { !["no", "false", "0"].contains($0.lowercased()) } ?? true

    /// The pool every web view uses (process cache control, self-tests).
    var sharedProcessPool: WKProcessPool { processPool }

    /// For web views not made through `makeConfiguration` (onboarding, the localStorage
    /// importer): the shared pool, before anything reads `configuration.processPool`.
    func useSharedPool(_ configuration: WKWebViewConfiguration) {
        configuration.setValue(processPool, forKey: "processPool")
        Self.useWebBrowserCacheModel(processPool)
    }

    func makeConfiguration(isPrivate: Bool, group: PrivateGroup = .user) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        // Before anything reads `processPool` (that would make the configuration a pool of its own).
        if !Bench.plainWebView { configuration.setValue(processPool, forKey: "processPool") }   // deprecated as API, still honoured
        Self.useWebBrowserCacheModel(configuration.processPool)
        if Bench.plainWebView {   // bench reference: WebKit's defaults, Safari's user agent
            configuration.websiteDataStore = dataStore(isPrivate: isPrivate, group: group)
            configuration.applicationNameForUserAgent = Self.applicationName
            if let source = BenchResearch.initScript {   // the research bench's own measuring script, as in every variant
                configuration.userContentController.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            }
            return configuration
        }
        configuration.websiteDataStore = dataStore(isPrivate: isPrivate, group: group)
        configuration.applicationNameForUserAgent = Self.applicationName
        configuration.suppressesIncrementalRendering = false
        configuration.allowsAirPlayForMediaPlayback = true
        configuration.upgradeKnownHostsToHTTPS = true
        // Like Safari: no autoplay with sound until the user interacts (battery, sanity).
        configuration.mediaTypesRequiringUserActionForPlayback = .audio

        let preferences = configuration.preferences
        preferences.isElementFullscreenEnabled = true
        preferences.isFraudulentWebsiteWarningEnabled = true
        preferences.javaScriptCanOpenWindowsAutomatically = false
        preferences.isTextInteractionEnabled = true
        // Hidden tabs stop running entirely: the biggest battery win there is.
        // Pages playing audio or capturing media are kept running by WebKit.
        preferences.hiddenPagePolicy = .suspend
        // Backspace never navigates back (Safari, Chrome); WebKit's default does.
        let backspace = NSSelectorFromString("_setBackspaceKeyNavigationEnabled:")
        if let method = class_getInstanceMethod(type(of: preferences), backspace) {
            typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(method_getImplementation(method), to: Setter.self)(preferences, backspace, false)
        }
        // Web Inspector, "Inspect Element", picture in picture (Features).
        Features.configure(preferences)
        WebFeatureFlags.apply(to: preferences, isPrivate: isPrivate)
        // A tab coming back on screen shows its last frame at once instead of blocking the
        // app until its web content process paints again (up to 250 ms: a busy page froze
        // every click or shortcut that switched to it). Hidden tabs are suspended, so that
        // frame is what the page shows; the page's next frame follows as usual.
        let waits = NSSelectorFromString("_setWaitsForPaintAfterViewDidMoveToWindow:")
        if configuration.responds(to: waits) {
            typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(configuration.method(for: waits), to: Setter.self)(configuration, waits, false)
        }

        let pagePreferences = WKWebpagePreferences()
        pagePreferences.allowsContentJavaScript = true
        pagePreferences.preferredContentMode = .desktop
        configuration.defaultWebpagePreferences = pagePreferences

        configureFresh(configuration, isPrivate: isPrivate)
        return configuration
    }

    /// The configuration behind a Chromium tab (ChromiumWebView): the same message handlers as a WebKit tab's, none
    /// of WebKit's content blocking.
    func makeChromiumConfiguration(isPrivate: Bool, group: PrivateGroup = .user) -> WKWebViewConfiguration {
        let wasBuilding = ChromiumScripts.building
        ChromiumScripts.building = true
        defer { ChromiumScripts.building = wasBuilding }
        return makeConfiguration(isPrivate: isPrivate, group: group)
    }

    /// Gives a configuration its own user content controller with the app's
    /// handlers (also used for window.open, whose configuration WebKit copies
    /// from the opener).
    func configureFresh(_ configuration: WKWebViewConfiguration, isPrivate: Bool) {
        // Records its message handlers, so a Chromium tab can route its pages' messages to them (ChromiumWebView).
        let controller = KiteUserContentController()
        let forChromium = ChromiumScripts.building
        configuration.userContentController = controller
        // Research bench only (KITE_BENCH_INIT_JS): the same document-start script in every variant, the plain one too.
        if let source = BenchResearch.initScript {
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        if Bench.plainWebView { return }
        InternalPages.shared.register(on: configuration)
        BlockerBridge.registerResources(on: configuration)   // `$redirect` stand-ins (a URL scheme of BlockerKit's)
        // Chromium tabs: uBlock Origin blocks (ChromiumBlocker), the engine sends Global Privacy Control itself,
        // and WebKit's media identity shim doesn't apply.
        if Preferences.shared.adBlocking, !forChromium { blocker.attach(to: controller, isPrivate: isPrivate) }
        if !forChromium { NavigationPrivacy.install(on: controller) }   // Global Privacy Control on macOS before 27 (header list, script)
        // Bench A/B only (-KiteBenchNoPageScripts YES): what Kite's own frame scripts cost.
        if Bench.enabled, LaunchArguments.bool("KiteBenchNoPageScripts") { return }
        let skip = Bench.skippedScripts   // bench A/B only; empty otherwise
        if !skip.contains("password") { PasswordManager.shared.install(on: controller, isPrivate: isPrivate) }
        PasskeyRelay.shared.install(on: controller)   // only with Settings ▸ Passwords ▸ Passkeys through Google Chrome
        if !skip.contains("autofill") { AutofillManager.shared.install(on: controller) }
        if !skip.contains("loginsync") { LoginSync.shared.install(on: controller, isPrivate: isPrivate) }
        if !skip.contains("fullscreen") { PageFullscreen.shared.install(on: controller) }
        if !skip.contains("media"), !forChromium { MediaCompat.install(on: controller) }
        if !skip.contains("video") { VideoSniffer.install(on: controller) }
        if !skip.contains("linkpreload") { LinkPreload.install(on: controller, isPrivate: isPrivate, chromium: forChromium) }
        if !skip.contains("linknet") { LinkNet.install(on: controller, isPrivate: isPrivate) }           // Performance mode only
    }
}

/// Private windows sharing one ephemeral data store.
enum PrivateGroup: Hashable { case user, agent }

/// Small wrappers around WebKit SPI that has no public equivalent. Each checks
/// that the method exists, so a WebKit change only disables the feature.
@MainActor
enum WebKitPrivate {
    #if DEBUG
    static let muteVerificationPages = LaunchArguments.bool("KiteMuteVerificationPages")
    #endif

    static func setPageMuted(_ webView: WKWebView, _ muted: Bool) {
        if let chromium = webView as? ChromiumWebView { chromium.isMuted = muted || Tab.mutesAllPages; return }
        #if DEBUG
        let muted = muted || muteVerificationPages
        #endif
        let selector = NSSelectorFromString("_setPageMuted:")
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return }
        typealias Function = @convention(c) (AnyObject, Selector, UInt) -> Void
        let function = unsafeBitCast(method_getImplementation(method), to: Function.self)
        function(webView, selector, muted ? 1 : 0)   // _WKMediaAudioMuted
    }

    /// Closes the page now (`-[WKWebView _close]`) instead of when the last reference to the web
    /// view goes (an animation, a pending callback, an autorelease pool, a menu item's closure):
    /// its web content process exits (or goes to WebKit's process cache) at once. For web views the
    /// app is done with: a closed or slept tab, a dropped preloaded or parked page, the spare.
    /// Runs on the next main-queue turn, so never inside the WebKit callback that dropped the page.
    /// Skipped while the page is in element fullscreen or has a media presentation open (picture
    /// in picture, video fullscreen): those go when the web view does, as before.
    static func closePage(_ webView: WKWebView) {
        if let chromium = webView as? ChromiumWebView { chromium.closePage(); return }
        guard closesPages, webView.responds(to: closeSelector) else { return }
        final class Once { var done = false }
        let once = Once()
        let close: @MainActor () -> Void = {
            guard !once.done else { return }
            once.done = true
            guard webView.fullscreenState == .notInFullscreen, allMediaPresentationsClosed(webView) else { return }
            webView.perform(closeSelector)
            releaseScripts(of: webView)
            WebProcessCache.pageClosed()
        }
        // A hidden page's process may get no CPU to exit with (`hurry`) and keep all its memory for minutes. It is
        // closed once it answered, that is, while it runs. A page playing sound does run, and goes silent at once.
        guard TaskManager.webProcessID(webView) != nil, !isPlayingAudio(webView) else {
            DispatchQueue.main.async { MainActor.assumeIsolated { close() } }
            return
        }
        hurry(webView) { DispatchQueue.main.async { MainActor.assumeIsolated { close() } } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MainActor.assumeIsolated { close() } }
    }

    /// A closed page's script controller: WebKit's message handlers hold on to the controller they are added to, so with
    /// a handler left it is never freed, and neither are the page's own scripts nor the blocker's note of its last address
    /// (private windows' too). Every web view has a controller of its own (`configureFresh`).
    static func releaseScripts(of webView: WKWebView) {
        let controller = webView.configuration.userContentController
        WebEngine.shared.blocker.forget(controller)
        controller.removeAllScriptMessageHandlers()
        controller.removeAllUserScripts()
    }

    private static let closeSelector = NSSelectorFromString("_close")
    /// `-KiteClosePages NO` (A/B): pages close when their web view is freed, as before.
    static let closesPages = LaunchArguments.string("KiteClosePages").map { !["no", "false", "0"].contains($0.lowercased()) } ?? true

    /// `-[WKWebView _allMediaPresentationsClosed]`: no picture in picture or video fullscreen (true without the SPI).
    static func allMediaPresentationsClosed(_ webView: WKWebView) -> Bool {
        let selector = NSSelectorFromString("_allMediaPresentationsClosed")
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return true }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(method_getImplementation(method), to: Getter.self)(webView, selector)
    }

    /// `-[WKWebView _isClosed]` (self-tests).
    static func isClosed(_ webView: WKWebView) -> Bool {
        let selector = NSSelectorFromString("_isClosed")
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return false }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(method_getImplementation(method), to: Getter.self)(webView, selector)
    }

    /// Removes every back/forward item except the current one (`-[WKBackForwardList _clear]`).
    static func clearBackForwardList(_ webView: WKWebView) {
        // Chromium: the engine keeps only the entry on screen (DevTools `Page.resetNavigationHistory`).
        if let chromium = webView as? ChromiumWebView {
            Task { @MainActor in _ = try? await chromium.devTools("Page.resetNavigationHistory") }
            return
        }
        let list = webView.backForwardList
        let selector = NSSelectorFromString("_clear")
        guard list.responds(to: selector) else { return }
        list.perform(selector)
    }

    /// Drops the page's back/forward cache (`-[WKWebView _clearBackForwardCache]`): the
    /// earlier pages kept for an instant Back, including a whole suspended web content
    /// process for a page of another site. The back list itself stays (Back reloads).
    static func clearBackForwardCache(_ webView: WKWebView) {
        let selector = NSSelectorFromString("_clearBackForwardCache")
        guard webView.responds(to: selector) else { return }
        webView.perform(selector)
    }

    /// Runs WebKit's process-suspension memory release in `webView`'s web content
    /// process, then resumes it (`_processWillSuspendForTesting:` /
    /// `_processDidResumeForTesting`: the same IPC the process throttler sends). The
    /// resume goes out when the release is done, and in any case within a second, so
    /// a page can never stay frozen.
    /// The process gets the priority to do it now (`hurry`).
    static func releaseProcessMemory(_ webView: WKWebView) {
        let suspend = NSSelectorFromString("_processWillSuspendForTesting:")
        let resume = NSSelectorFromString("_processDidResumeForTesting")
        guard let method = class_getInstanceMethod(WKWebView.self, suspend), webView.responds(to: resume) else { return }
        final class Once { var done = false }
        let once = Once()
        let resumeOnce: @MainActor () -> Void = { [weak webView] in
            guard !once.done else { return }
            once.done = true
            _ = webView?.perform(resume)
        }
        typealias Function = @convention(c) (AnyObject, Selector, @escaping @convention(block) () -> Void) -> Void
        hurry(webView)
        unsafeBitCast(method_getImplementation(method), to: Function.self)(webView, suspend) {
            DispatchQueue.main.async { MainActor.assumeIsolated { resumeOnce() } }
        }
        hurry(webView)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MainActor.assumeIsolated { resumeOnce() } }
    }

    /// macOS gives the process of a hidden page its lowest priority: with other apps busy it gets no CPU at all, for
    /// minutes. A message waits there unread, so a memory release ran when the user came back to the tab: nothing
    /// saved, and the switch paid for it. WebKit holds a foreground assertion on the process while it evaluates a
    /// script, so one evaluation before a message and one after it carry that message through.
    private static func hurry(_ webView: WKWebView, then: @escaping @MainActor () -> Void = {}) {
        webView.evaluateJavaScript("0", in: nil, in: .defaultClient) { _ in then() }
    }

    /// Tier 1 compaction: runs WebKit's process-suspension memory release (GC, decoded
    /// images, JIT code, caches) and leaves the background web content process suspended
    /// until `resumeCompactedProcess(_:)` is called (on pointer approach, hover, or select).
    /// Returns true if the SPI is present and suspension was requested.
    @discardableResult
    static func suspendProcessForCompaction(_ webView: WKWebView, completion: (@MainActor () -> Void)? = nil) -> Bool {
        let suspend = NSSelectorFromString("_processWillSuspendForTesting:")
        let resume = NSSelectorFromString("_processDidResumeForTesting")
        guard let method = class_getInstanceMethod(WKWebView.self, suspend), webView.responds(to: resume) else { return false }
        typealias Function = @convention(c) (AnyObject, Selector, @escaping @convention(block) () -> Void) -> Void
        unsafeBitCast(method_getImplementation(method), to: Function.self)(webView, suspend) {
            DispatchQueue.main.async { MainActor.assumeIsolated { completion?() } }
        }
        return true
    }

    /// Resumes a web content process previously suspended by `suspendProcessForCompaction(_:)`.
    static func resumeCompactedProcess(_ webView: WKWebView) {
        let resume = NSSelectorFromString("_processDidResumeForTesting")
        guard webView.responds(to: resume) else { return }
        _ = webView.perform(resume)
    }

    /// `_WKRenderingProgressEventFirstVisuallyNonEmptyLayout`.
    static let firstVisuallyNonEmptyLayout: UInt = 1 << 1

    /// Asks WebKit to report these rendering milestones (`_WKRenderingProgressEvents`) to the
    /// navigation delegate's `_webView:renderingProgressDidChange:`.
    static func observeRenderingProgress(_ webView: WKWebView, _ events: UInt) {
        let selector = NSSelectorFromString("_setObservedRenderingProgressEvents:")
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, UInt) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(webView, selector, events)
    }

    /// Runs `body` once WebKit's next layer tree update of `webView` is on screen
    /// (`-[WKWebView _doAfterNextPresentationUpdate:]`); at once without that SPI.
    static func doAfterNextPresentationUpdate(_ webView: WKWebView, _ body: @escaping @MainActor () -> Void) {
        if let chromium = webView as? ChromiumWebView { chromium.afterNextFrames(body); return }
        let selector = NSSelectorFromString("_doAfterNextPresentationUpdate:")
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { body(); return }
        typealias Function = @convention(c) (AnyObject, Selector, @convention(block) () -> Void) -> Void
        let block: @convention(block) () -> Void = { MainActor.assumeIsolated { body() } }
        unsafeBitCast(method_getImplementation(method), to: Function.self)(webView, selector, block)
    }

    static func isPlayingAudio(_ webView: WKWebView) -> Bool {
        if let chromium = webView as? ChromiumWebView { return chromium.isAudible }
        let selector = NSSelectorFromString("_isPlayingAudio")
        guard webView.responds(to: selector) else { return false }
        return (webView.value(forKey: "_isPlayingAudio") as? Bool) ?? false
    }
}

/// WebKit feature flags (the ones Safari's Develop ▸ Feature Flags lists), set by key
/// through `-[WKPreferences _setEnabled:forFeature:]`. A key this WebKit doesn't
/// know is skipped.
@MainActor
enum WebFeatureFlags {
    /// Kite's own choices, applied to every configuration.
    static let defaults: [String: Bool] = [
        // At rest, pages render near 60 fps (WebKit's and Safari's default); while the user
        // scrolls, types or clicks in a window, and for a moment after, at the display's rate
        // (120 Hz on ProMotion): AdaptiveFrameRate flips this flag live. Script-driven motion
        // (smooth-scroll libraries, scroll-linked headers, canvas, JS transitions) keeps pace
        // with WebKit's 120 Hz scrolling, while a page animating on its own (ads, carousels,
        // benchmarks) doesn't pay twice the CPU and keeps WebKit's full idle window for
        // opportunistic GC. `-KiteAdaptiveFrameRate NO`: always the display's rate (as before).
        "PreferPageRenderingUpdatesNear60FPSEnabled": true,
        // Sites' own `<script type=speculationrules>` prefetches (WordPress 6.8+, Shopify…): the
        // page's HTML is fetched as the button goes down on (or the pointer rests on) a link the
        // site listed, and the click uses it. Preview (off) in macOS 27.2's WebKit, stable and on
        // in WebKit's main. Checked in EngineSelfTest: a prefetched 503 is never shown (the April
        // 2026 regression, WebKit bug 312221); real sites' links open full pages. Not where Kite
        // loads links itself (`speculationPrefetch`).
        "SpeculationRulesPrefetchEnabled": true,
    ]

    private static let features: [String: NSObject] = {
        let selector = NSSelectorFromString("_features")
        guard let method = class_getClassMethod(WKPreferences.self, selector) else { return [:] }
        typealias Getter = @convention(c) (AnyClass, Selector) -> NSArray
        let all = unsafeBitCast(method_getImplementation(method), to: Getter.self)(WKPreferences.self, selector)
        var byKey: [String: NSObject] = [:]
        for case let feature as NSObject in all {
            if let key = feature.value(forKey: "key") as? String { byKey[key] = feature }
        }
        return byKey
    }()

    private static let setter: IMP? = class_getInstanceMethod(WKPreferences.self, NSSelectorFromString("_setEnabled:forFeature:"))
        .map(method_getImplementation)

    static let flags: [String: Bool] = {
        var flags = defaults
        if !AdaptiveFrameRate.launchEnabled { flags[near60] = false }
        flags.merge(overrides) { $1 }
        return flags
    }()

    /// `-KiteWebFeatures Key=0,Other=1`: experiments and A/B runs (debug and bench builds).
    static let overrides: [String: Bool] = {
        var flags: [String: Bool] = [:]
        #if DEBUG || KITE_BENCH
        for item in (LaunchArguments.string("KiteWebFeatures") ?? "").split(separator: ",") {
            let pair = item.split(separator: "=")
            if pair.count == 2 { flags[String(pair[0])] = pair[1] == "1" || pair[1] == "YES" }
        }
        #endif
        return flags
    }()

    static func apply(to preferences: WKPreferences, isPrivate: Bool) {
        for (key, on) in flags where key != speculation { set(key, on, in: preferences) }
        set(speculation, speculationPrefetch(isPrivate: isPrivate), in: preferences)
    }

    static let speculation = "SpeculationRulesPrefetchEnabled"

    /// Sites' speculation-rules prefetches, unless Kite loads the page's links itself: in Performance
    /// mode a normal window's Preloader loads a hovered or pressed link as a whole hidden page, which
    /// the click takes over, and WebKit's prefetch of the same link (only its HTML, into the page's own
    /// prefetch cache) would be a second request for it that nothing uses (PreloadSelfTest). Private
    /// windows (no Preloader), Efficiency and Balanced keep WebKit's. `-KiteWebFeatures` fixes it either way.
    static func speculationPrefetch(isPrivate: Bool) -> Bool {
        if let fixed = overrides[speculation] { return fixed }
        return (flags[speculation] ?? false) && (isPrivate || !Predict.mode.preloads)
    }

    /// Performance mode switched on or off: the open normal-window pages follow. A document reads the
    /// setting as it loads (measured: turning it on for a loaded page prefetches nothing until its next
    /// load), so a page open across the switch follows from its next navigation.
    static func preloadModeChanged() {
        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] where !controller.model.isPrivate {
            for tab in controller.model.allTabs {
                guard let webView = tab.webView, !tab.isPrivate else { continue }
                let on = speculationPrefetch(isPrivate: false)
                if isEnabled(speculation, in: webView.configuration.preferences) != on {
                    set(speculation, on, in: webView.configuration.preferences)
                }
            }
        }
    }

    private static func set(_ key: String, _ on: Bool, in preferences: WKPreferences) {
        guard let setter, let feature = features[key] else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void
        unsafeBitCast(setter, to: Setter.self)(preferences, NSSelectorFromString("_setEnabled:forFeature:"), on, feature)
    }

    static let near60 = "PreferPageRenderingUpdatesNear60FPSEnabled"

    /// Pages in agents' off-screen windows (nobody sees them) render near 60 fps,
    /// WebKit's default, whatever the input; pages in windows on screen follow
    /// AdaptiveFrameRate. Takes effect at once (WebKit applies preference changes to
    /// the live page); setting the current value again does nothing.
    static func setOffscreen(_ offscreen: Bool, for webView: WKWebView?) {
        guard let webView else { return }
        AdaptiveFrameRate.setOffscreen(offscreen, webView)
    }

    /// Sets the page's 60 fps preference (`near60`), unless it already has that value: each
    /// change sends the page's whole preference store to its web content process.
    /// False when the value was already set (or this WebKit has no such feature).
    @discardableResult
    static func setRendersNear60(_ on: Bool, for webView: WKWebView) -> Bool {
        guard features[near60] != nil, rendersNear60(webView) != on else { return false }
        set(near60, on, in: webView.configuration.preferences)
        return true
    }

    /// Whether the page renders near 60 fps (nil: unknown to this WebKit).
    static func rendersNear60(_ webView: WKWebView?) -> Bool? {
        guard let webView, let feature = features[near60], let getter else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        return unsafeBitCast(getter, to: Getter.self)(webView.configuration.preferences, NSSelectorFromString("_isEnabledForFeature:"), feature)
    }

    private static let getter: IMP? = class_getInstanceMethod(WKPreferences.self, NSSelectorFromString("_isEnabledForFeature:"))
        .map(method_getImplementation)

    /// Whether `key` is on in the page's preferences (nil: unknown to this WebKit).
    static func isEnabled(_ key: String, in preferences: WKPreferences) -> Bool? {
        guard let feature = features[key], let getter else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        return unsafeBitCast(getter, to: Getter.self)(preferences, NSSelectorFromString("_isEnabledForFeature:"), feature)
    }

    #if DEBUG

    /// Self-tests: sets `key` in `preferences` (A/B within one run).
    static func setForTesting(_ key: String, _ on: Bool, in preferences: WKPreferences) { set(key, on, in: preferences) }
    #endif
}
