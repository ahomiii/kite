import UIKit
import WebKit

/// Builds web view configurations. Everything that can be shared is shared (one process
/// pool, the data store, compiled content rules); only the user content controller is
/// per tab, because the ad blocker sets per-navigation scripts. Same model as the Mac app
/// (Sources/Kite/Web/WebEngine.swift); measurements in docs/ios-performance.md.
@MainActor
final class WebEngine {
    static let shared = WebEngine()

    let blocker = BlockerBridge()
    private(set) var isStarted = false

    /// WebKit's one-time set-up (the process pool, the rule list store: ~20–35 ms on the main
    /// thread) and the blocker's start (it looks its compiled lists up off the main thread).
    /// Not at launch: right after the session is read when a page will load (SceneDelegate),
    /// else after the first frame (a launch to the start page needs no web view to draw it),
    /// and in any case before the first configuration or a background refresh. Once.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        // WebKit's first use (the blocker's rule list store) is where its own one-time set-up
        // runs; a separate mark tells that apart from the blocker's work.
        _ = WKContentRuleListStore.default()
        Launch.mark("webKitInitialized")
        blocker.start()
        Launch.mark("blockerStarted")
    }

    /// One process pool for every web view (Safari's model): a configuration without one
    /// gets its own pool, and each new pool re-reads fonts and WebKit defaults for its first
    /// web content process.
    private lazy var processPool = WKProcessPool()
    private static var cacheModelSet = false

    /// Safari's cache model (`kWKCacheModelPrimaryWebBrowser`: a large HTTP disk cache, a
    /// larger memory cache whose decoded data is dropped after 60 s) instead of the
    /// document-browser one WKWebView apps get, which evicts a day of browsing.
    /// `WKContextSetCacheModel` is exported C SPI (present in iOS WebKit, checked by
    /// KiteTests/PerfSPITests); global, so set once with the first configuration.
    private static func useWebBrowserCacheModel(_ pool: WKProcessPool) {
        guard !cacheModelSet else { return }
        cacheModelSet = true
        typealias SetCacheModel = @convention(c) (UnsafeRawPointer, UInt32) -> Void
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "WKContextSetCacheModel") else { return }
        unsafeBitCast(symbol, to: SetCacheModel.self)(Unmanaged.passUnretained(pool).toOpaque(), 2)
    }

    /// `WKContextGetCacheModel` of the shared pool (tests): 2 = primary web browser.
    var cacheModel: UInt32? {
        typealias GetCacheModel = @convention(c) (UnsafeRawPointer) -> UInt32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "WKContextGetCacheModel") else { return nil }
        return unsafeBitCast(symbol, to: GetCacheModel.self)(Unmanaged.passUnretained(processPool).toOpaque())
    }

    // MARK: Private browsing

    /// The ephemeral store of private tabs; dropped with the last private tab, so the next
    /// private session starts with no cookies.
    private var privateStore: WKWebsiteDataStore?

    func dataStore(isPrivate: Bool) -> WKWebsiteDataStore {
        guard isPrivate else { return .default() }
        if let privateStore { return privateStore }
        let store = WKWebsiteDataStore.nonPersistent()
        privateStore = store
        return store
    }

    func privateTabsClosed() {
        privateStore = nil
        blocker.clearSessionOverrides()
        RecentlyClosed.shared.forgetPrivate()
        PrivateBrowsingEnded.run()
    }

    // MARK: Configuration

    func makeConfiguration(isPrivate: Bool) -> WKWebViewConfiguration {
        start()
        Launch.mark("webConfigurationStart")
        let configuration = WKWebViewConfiguration()
        // Before anything reads `processPool` (that would give the configuration a pool of its own).
        configuration.setValue(processPool, forKey: "processPool")
        Self.useWebBrowserCacheModel(configuration.processPool)
        configuration.websiteDataStore = dataStore(isPrivate: isPrivate)
        MediaCompat.configure(configuration)
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsAirPlayForMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        configuration.upgradeKnownHostsToHTTPS = true
        configuration.suppressesIncrementalRendering = false
        configuration.mediaTypesRequiringUserActionForPlayback = .audio
        configuration.dataDetectorTypes = [.phoneNumber, .link, .calendarEvent, .address]
        configuration.ignoresViewportScaleLimits = true   // Safari: pinch-zoom always works

        let preferences = configuration.preferences
        preferences.isElementFullscreenEnabled = true
        preferences.isFraudulentWebsiteWarningEnabled = true
        preferences.javaScriptCanOpenWindowsAutomatically = !Preferences.shared.blockPopups   // Block Pop-ups
        preferences.isTextInteractionEnabled = true
        // Hidden tabs (out of the view tree) stop running: no timers, no rendering. Pages
        // playing audio or capturing are kept running by WebKit.
        preferences.inactiveSchedulingPolicy = .suspend
        WebFeatureFlags.apply(to: preferences)
        // A tab coming back on screen shows its last frame at once instead of blocking the
        // main thread until its web content process paints again (up to 250 ms). Hidden tabs
        // are suspended, so that frame is what the page shows.
        WebKitPrivate.setBool(configuration, "_setWaitsForPaintAfterViewDidMoveToWindow:", false)

        let pagePreferences = WKWebpagePreferences()
        pagePreferences.allowsContentJavaScript = true
        // iPad: desktop sites (Safari's default), iPhone: mobile.
        pagePreferences.preferredContentMode = UIDevice.current.userInterfaceIdiom == .pad && Preferences.shared.requestDesktopOnIPad
            ? .desktop : .recommended
        configuration.defaultWebpagePreferences = pagePreferences

        configureFresh(configuration, isPrivate: isPrivate)
        Launch.mark("webConfigurationEnd")
        return configuration
    }

    /// A fresh user content controller with the app's scripts (also for window.open,
    /// whose configuration WebKit copies from the opener).
    func configureFresh(_ configuration: WKWebViewConfiguration, isPrivate: Bool) {
        let controller = WKUserContentController()
        configuration.userContentController = controller
        if Preferences.shared.adBlocking { blocker.attach(to: controller, isPrivate: isPrivate) }
        MediaCompat.install(on: controller)
        PageScripts.installAll(on: controller, isPrivate: isPrivate)
    }

    // MARK: Spare web view

    /// One web view whose web content process is already running, for the next new tab
    /// (WebKit starts a page's process only at its first load: 60–230 ms on a Mac). Made
    /// when the user starts editing the address of a tab that has no web view yet (a new
    /// tab, a restored or slept one): a live tab navigates in its own web view, so a spare
    /// there would only cost a process. Never for private tabs, in Low Power Mode or in
    /// the background; dropped after 60 s, on memory pressure and when the app leaves the
    /// screen.
    private var spare: KiteWebView?
    private var spareExpiry: DispatchWorkItem?
    private var sparePending = false
    /// Web views that started as the spare: their `about:blank` back item is removed at the
    /// first real commit (else Back would lead to a blank page).
    private let fromSpare = NSHashTable<KiteWebView>.weakObjects()

    /// Whether a window on screen shows a tab that would take the spare.
    private func spareWouldBeUsed(isPrivate: Bool) -> Bool {
        BrowserViewController.all.contains { browser in
            browser.viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive
                && browser.store.isPrivate == isPrivate && !(browser.store.selected?.hasWebView ?? false)
        }
    }

    func prepareSpareWebView(isPrivate: Bool) {
        guard !isPrivate, spare == nil, !sparePending, !ProcessInfo.processInfo.isLowPowerModeEnabled,
              UIApplication.shared.applicationState != .background,
              spareWouldBeUsed(isPrivate: isPrivate) || Bench.enabled else { return }
        sparePending = true
        // After the keystroke's frame is on screen; long before a URL is typed out.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [self] in
            sparePending = false
            guard spare == nil, UIApplication.shared.applicationState != .background else { return }
            let webView = KiteWebView(frame: .zero, configuration: makeConfiguration(isPrivate: false))
            webView.load(URLRequest(url: URL(string: "about:blank")!))
            spare = webView
            let expiry = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.dropSpareWebView() } }
            spareExpiry = expiry
            DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: expiry)
        }
    }

    func takeSpareWebView(isPrivate: Bool) -> KiteWebView? {
        guard !isPrivate, let webView = spare else { return nil }
        spare = nil
        spareExpiry?.cancel()
        spareExpiry = nil
        fromSpare.add(webView)
        return webView
    }

    /// The spare, kept: the session to warm connections in (Preconnect on a new tab).
    func spareWebViewForHints(isPrivate: Bool) -> WKWebView? { isPrivate ? nil : spare }

    func dropSpareWebView() {
        spareExpiry?.cancel()
        spareExpiry = nil
        if let spare { WebKitPrivate.closePage(spare) }
        spare = nil
    }

    var spareForBench: KiteWebView? { spare }

    /// A web view committed a page (WebHooks.didCommit, installed by TabLifecycle).
    func didCommit(_ webView: KiteWebView) {
        guard fromSpare.contains(webView) else { return }
        fromSpare.remove(webView)
        WebKitPrivate.clearBackForwardList(webView)
    }
}

/// Document-start scripts other features add to every tab (passwords, reader, find…).
/// A feature registers once at launch; `installAll` runs for each new controller.
@MainActor
enum PageScripts {
    private static var installers: [(WKUserContentController, Bool) -> Void] = []

    static func register(_ installer: @escaping (WKUserContentController, _ isPrivate: Bool) -> Void) {
        installers.append(installer)
    }

    static func installAll(on controller: WKUserContentController, isPrivate: Bool) {
        for installer in installers { installer(controller, isPrivate) }
    }
}

/// Small wrappers around WebKit SPI with no public equivalent. Each checks that the
/// method exists, so a WebKit change only disables the feature (KiteTests/PerfSPITests
/// lists which exist in the iOS WebKit the app runs on).
@MainActor
enum WebKitPrivate {
    static let firstVisuallyNonEmptyLayout: UInt = 1 << 1

    /// Calls a `-(void)set…:(BOOL)` SPI setter if `object` has it.
    static func setBool(_ object: NSObject, _ name: String, _ value: Bool) {
        let selector = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(type(of: object), selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(object, selector, value)
    }

    static func observeRenderingProgress(_ webView: WKWebView, _ events: UInt) {
        let selector = NSSelectorFromString("_setObservedRenderingProgressEvents:")
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, UInt) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(webView, selector, events)
    }

    /// Drops the page's back/forward cache (`-[WKWebView _clearBackForwardCache]`): the
    /// earlier pages kept for an instant Back, including a whole suspended web content
    /// process for a page of another site. The back list stays (Back reloads).
    static func clearBackForwardCache(_ webView: WKWebView) {
        let selector = NSSelectorFromString("_clearBackForwardCache")
        guard webView.responds(to: selector) else { return }
        webView.perform(selector)
    }

    /// Removes every back/forward item except the current one (`-[WKBackForwardList _clear]`).
    static func clearBackForwardList(_ webView: WKWebView) {
        let list = webView.backForwardList
        let selector = NSSelectorFromString("_clear")
        guard list.responds(to: selector) else { return }
        list.perform(selector)
    }

    /// Closes the page (`-[WKWebView _close]`, the Mac's explicit page close): its web content
    /// process exits even if something still holds the web view (an animation, a pending
    /// callback, a closure). On the next main-queue turn (never inside the WebKit callback that
    /// dropped the page); not while the page is in element fullscreen or has picture in picture /
    /// video fullscreen open (those go with the web view, as before). A slept or closed tab comes
    /// back in a new web view from its record, never this one.
    static func closePage(_ webView: WKWebView) {
        guard webView.responds(to: closeSelector) else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard webView.fullscreenState == .notInFullscreen, allMediaPresentationsClosed(webView) else { return }
                webView.perform(closeSelector)
            }
        }
    }

    private static let closeSelector = NSSelectorFromString("_close")

    /// `-[WKWebView _allMediaPresentationsClosed]`: no picture in picture or video fullscreen (true without the SPI).
    static func allMediaPresentationsClosed(_ webView: WKWebView) -> Bool {
        let selector = NSSelectorFromString("_allMediaPresentationsClosed")
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return true }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(method_getImplementation(method), to: Getter.self)(webView, selector)
    }

    /// `-[WKWebView _isClosed]` (tests); nil without the SPI.
    static func isClosed(_ webView: WKWebView) -> Bool? {
        let selector = NSSelectorFromString("_isClosed")
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(method_getImplementation(method), to: Getter.self)(webView, selector)
    }

    static func setPageMuted(_ webView: WKWebView, _ muted: Bool) {
        let selector = NSSelectorFromString("_setPageMuted:")
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return }
        typealias Function = @convention(c) (AnyObject, Selector, UInt) -> Void
        unsafeBitCast(method_getImplementation(method), to: Function.self)(webView, selector, muted ? 1 : 0)
    }

    static func isPlayingAudio(_ webView: WKWebView) -> Bool {
        let selector = NSSelectorFromString("_isPlayingAudio")
        guard webView.responds(to: selector) else { return false }
        return (webView.value(forKey: "_isPlayingAudio") as? Bool) ?? false
    }

    /// Runs `body` once WebKit's next layer tree update is on screen.
    static func doAfterNextPresentationUpdate(_ webView: WKWebView, _ body: @escaping @MainActor () -> Void) {
        let selector = NSSelectorFromString("_doAfterNextPresentationUpdate:")
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { body(); return }
        typealias Function = @convention(c) (AnyObject, Selector, @convention(block) () -> Void) -> Void
        let block: @convention(block) () -> Void = { MainActor.assumeIsolated { body() } }
        unsafeBitCast(method_getImplementation(method), to: Function.self)(webView, selector, block)
    }
}

/// WebKit feature flags (Safari's Settings ▸ Advanced ▸ Feature Flags), set by key through
/// `-[WKPreferences _setEnabled:forFeature:]`. A key this WebKit doesn't know is skipped.
@MainActor
enum WebFeatureFlags {
    /// Kite's choices, applied to every configuration.
    static let defaults: [String: Bool] = [
        // Pages render at the display's rate (120 Hz on ProMotion iPhones and iPads) instead
        // of WebKit's "near 60 fps": script-driven motion (scroll-linked headers, canvas, JS
        // transitions) keeps pace with the 120 Hz scrolling. A page that doesn't animate
        // renders nothing either way; Low Power Mode and thermal pressure still throttle
        // (WebKit). The app opts into >60 Hz with CADisableMinimumFrameDurationOnPhone.
        "PreferPageRenderingUpdatesNear60FPSEnabled": false,
    ]

    static let features: [String: NSObject] = {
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

    private static let setterSelector = NSSelectorFromString("_setEnabled:forFeature:")
    private static let setter: IMP? = class_getInstanceMethod(WKPreferences.self, setterSelector).map(method_getImplementation)

    static func apply(to preferences: WKPreferences) {
        for (key, on) in defaults { set(key, on, in: preferences) }
    }

    static func set(_ key: String, _ on: Bool, in preferences: WKPreferences) {
        guard let setter, let feature = features[key] else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void
        unsafeBitCast(setter, to: Setter.self)(preferences, setterSelector, on, feature)
    }

    /// Whether `key` is on in `preferences` (tests); nil if this WebKit doesn't know it.
    static func isEnabled(_ key: String, in preferences: WKPreferences) -> Bool? {
        let selector = NSSelectorFromString("_isEnabledForFeature:")
        guard let feature = features[key], let method = class_getInstanceMethod(WKPreferences.self, selector) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        return unsafeBitCast(method_getImplementation(method), to: Getter.self)(preferences, selector, feature)
    }
}
