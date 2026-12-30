import AppKit
import WebKit

/// A Chromium tab dressed as Kite's web view (docs/chromium-engine.md, "Tabs").
///
/// It is a `KiteWebView` whose own WebKit page never loads (no web content process is ever started for it):
/// it shows the Chromium tab's page view instead and answers the WKWebView API Kite uses from the Chromium tab,
/// with KVO, and reports navigation to its `navigationDelegate` the way WebKit does. Its `configuration` is a
/// normal Kite configuration: its user content controller's message handlers receive the Chromium page's
/// messages (ChromiumBridge), and scripts added to it after the tab was made run in each new document.
@MainActor
final class ChromiumWebView: KiteWebView {
    /// The Chromium tab (an ArdiaCoreTab).
    let page: ACTab
    private let pageObject: NSObject
    let isPrivatePage: Bool
    private(set) weak var engineWindow: NSObject?
    private let receiver = TabReceiver()

    // State mirrored from the Chromium tab (KVO goes out when they change).
    private var currentURL: URL?
    private var currentTitle: String?
    private var pageLoading = false
    private var progress: Double = 0
    private var back = false
    private var forward = false
    private var secure = false
    private var theme: NSColor?
    private var committedOnce = false
    private var failedLoad = false
    /// Document-start scripts added to this tab's controller after the engine-wide set was built (agents' log
    /// capture, emulation …): run again at each commit.
    private var lastCommitURL: URL?
    /// Counts the documents this tab committed: what a WebKit tab's back/forward item is to the Preloader (the
    /// page a preload was started from is still the one on screen while this is unchanged).
    private(set) var documentNumber = 0

    // MARK: Registry

    private static var byTabId: [Int32: WeakBox] = [:]
    private final class WeakBox { weak var view: ChromiumWebView?; init(_ v: ChromiumWebView) { view = v } }

    static func find(tabId: Int32) -> ChromiumWebView? {
        guard let view = byTabId[tabId]?.view else { byTabId[tabId] = nil; return nil }
        return view
    }

    /// Every Chromium page Kite holds (tabs, hidden preloads, sleeping tabs).
    static var all: [ChromiumWebView] { byTabId.values.compactMap(\.view) }

    static func find(page: AnyObject) -> ChromiumWebView? {
        guard let tab: ACTab = ArdiaCore.cast(page), let id = tab.tabId else { return nil }
        return find(tabId: id)
    }

    // MARK: Making one

    /// A new Chromium tab showing nothing yet (`load` sends it somewhere).
    static func make(configuration: WKWebViewConfiguration, isPrivate: Bool) -> ChromiumWebView? {
        let runtime = ChromiumRuntime.shared
        guard runtime.isStarted else { return nil }
        guard let profile = runtime.profile(isPrivate: isPrivate) else { NSLog("Kite: no Chromium profile (private: \(isPrivate))"); return nil }
        guard let window = runtime.tabsWindow(isPrivate: isPrivate) else { NSLog("Kite: no Chromium tabs window"); return nil }
        // The spare tab made ahead (ChromiumPreload: blank, its renderer warm) when there is one.
        let spare = isPrivate ? nil : ChromiumPreload.takeSpare()
        guard let tab = spare ?? runtime.openingOwnTab({ window.openTab?("about:blank", profile: profile, foreground: false) ?? nil }) else {
            NSLog("Kite: the engine didn't open a tab")
            return nil
        }
        return ChromiumWebView(page: tab, window: window as? NSObject, configuration: configuration, isPrivate: isPrivate)
    }

    /// A new Chromium tab with a saved history (Back and Forward work; the current entry loads).
    static func make(configuration: WKWebViewConfiguration, isPrivate: Bool, restoring state: ChromiumTabState.State) -> ChromiumWebView? {
        let runtime = ChromiumRuntime.shared
        guard runtime.isStarted, let profile = runtime.profile(isPrivate: isPrivate),
              let window = runtime.tabsWindow(isPrivate: isPrivate),
              let tab = runtime.openingOwnTab({ window.restoreTab?(ChromiumTabState.enginePickle(state), profile: profile, foreground: false) ?? nil }),
              tab.tabId != nil else { return nil }
        return ChromiumWebView(page: tab, window: window as? NSObject, configuration: configuration, isPrivate: isPrivate)
    }

    /// The Kite tab showing this page (set by Tab.makeWebView).
    weak var kiteTab: Tab?

    /// Wraps a tab the engine made (a page's popup or target=_blank link, a restored tab).
    init(page: ACTab, window: NSObject?, configuration: WKWebViewConfiguration, isPrivate: Bool) {
        self.page = page
        self.pageObject = page as! NSObject
        self.engineWindow = window
        self.isPrivatePage = isPrivate
        super.init(frame: .zero, configuration: configuration)
        for view in subviews { view.isHidden = true }   // WebKit's own (empty) page
        receiver.owner = self
        ArdiaCore.set(pageObject, "delegate", receiver)
        if let id = page.tabId { Self.byTabId[id] = WeakBox(self) }
        attachPageView()
        if Tab.mutesAllPages { ArdiaCore.set(pageObject, "muted", true) }
        installDefaultCallbacks()
        // uBlock Origin's blocked requests count in the shield like WebKit's (the engine reports deltas).
        onBlockedRequests = { [weak self] count, url in
            guard let self else { return }
            ChromiumBlocker.shared.noteBlocked(tabCount: count, url: url, for: self)
        }
        syncAll(notify: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isChromium: Bool { true }

    /// The engine profile the page belongs to (ACProfile).
    var chromiumProfileObject: AnyObject? { page.profile ?? nil }

    /// Closes the Chromium tab (the view can't be used afterwards).
    func closePage() {
        if let id = page.tabId { Self.byTabId[id] = nil }
        ArdiaCore.set(pageObject, "delegate", nil)
        page.view?.removeFromSuperview()
        page.closeNow?()
        WebKitPrivate.releaseScripts(of: self)
    }

    // MARK: View

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil || isHiddenOrHasHiddenAncestor { page.noteShownByHost?(false) }
        else { activateInEngine() }
    }

    override func viewDidHide() {
        super.viewDidHide()
        page.noteShownByHost?(false)
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        activateInEngine()
    }

    // The engine can hide a background page or replace its native view when waking a renderer.
    // Check the view that actually belongs to the tab after activation, even without a resize.
    private func attachPageView() {
        guard let view = page.view else { return }
        if view.superview !== self {
            view.autoresizingMask = [.width, .height]
            addSubview(view)
            ChromiumFileDrop.install(on: view)
        }
        if view.frame != bounds { view.frame = bounds }
        if view.isHidden { view.isHidden = false }
    }

    /// Makes this page the engine's active tab (its tab strip's front tab), as Ardia does for the tab it shows.
    /// Chromium only lets its active tab go fullscreen, open a file chooser or show a JavaScript dialog (an
    /// alert, confirm or prompt from any other tab is cancelled unseen): every Kite tab lives in one hidden engine
    /// window per profile, so the tab the user is looking at has to be that window's active tab.
    func activateInEngine() {
        guard window != nil, !isHiddenOrHasHiddenAncestor, !(page.closed ?? true),
              let engineWindow: ACWindow = ArdiaCore.cast(engineWindow) else { return }
        if ChromiumRuntime.shared.isChangingTabs {
            attachPageView()
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.activateInEngine() } }
            return
        }
        page.noteShownByHost?(true)
        page.noteInShownSlot?()
        page.loadIfNeeded?()
        #if DEBUG
        if Self.skipsActivation { attachPageView(); return }   // the benchmark's "before"
        #endif
        engineWindow.activateTab?(page)
        attachPageView()
        ChromiumRuntime.shared.noteFront(self, in: engineWindow)
        refreshFrameSettings()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let old = window, newWindow !== old, let engineWindow: ACWindow = ArdiaCore.cast(engineWindow) {
            ChromiumRuntime.shared.pageLeft(self, window: old, in: engineWindow)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if window != nil, let engineWindow: ACWindow = ArdiaCore.cast(engineWindow) {
            ChromiumRuntime.shared.pageMoved(self, in: engineWindow)
        }
    }

    #if DEBUG
    /// The labels of the last context menu the engine handed over (test runs with `--ardia-background`).
    static var lastContextMenu: [String] = []
    static var menuPick: String?

    /// `-KiteChromiumNoActivation YES`: tabs are never made the engine's active tab (how Kite was before Dec 21).
    static let skipsActivation = LaunchArguments.bool("KiteChromiumNoActivation")
    #endif

    // MARK: Presentation

    /// `_doAfterNextPresentationUpdate:` for Chromium: once the page drew two frames in its window (it is on
    /// screen), at most `presentationWait` later (a window off screen draws none). Tab and the window wait for
    /// this before they take away the page that covered this one.
    func afterNextFrames(_ body: @escaping @MainActor () -> Void) {
        var done = false
        let once: @MainActor () -> Void = { if !done { done = true; body() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.presentationWait) { MainActor.assumeIsolated { once() } }
        guard window != nil else { return }
        Task { @MainActor in
            _ = try? await evaluatePage(expression: "new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => r(1))))",
                                        awaitPromise: true, timeout: Self.presentationWait + 0.5)
            once()
        }
    }

    static let presentationWait: TimeInterval = 0.5

    // MARK: Hidden pages (WebKit's `hiddenPagePolicy = .suspend`)

    /// Hidden Chromium pages are frozen by the engine's own freezing policy (`InfiniteTabsFreezing`, Ardia's
    /// settings, ChromiumBoot): it freezes a background page's whole browsing instance once it is eligible, never
    /// one that plays sound, captures, holds a WebSocket, WebRTC or other live connection (Ardia's patch), and
    /// thaws it when it is shown. Kite doesn't freeze pages itself: a page frozen apart from the pages it shares a
    /// browsing instance or process with stalled other tabs' loads (measured), and a freeze drops WebSockets.
    var isFrozen: Bool { page.frozen ?? false }

    /// A call into a hidden page an agent drives needs it running: a page the engine froze would never answer.
    private func thawForCall() {
        guard window == nil, AgentHooks.isControlled(self) || kiteTab.map(AgentHooks.isInUse) == true else { return }
        ArdiaCore.set(pageObject, "frozen", false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let view = page.view, !isHidden else { return super.hitTest(point) }
        return view.hitTest(convert(point, from: superview).applying(.identity)) ?? view
    }

    override func becomeFirstResponder() -> Bool {
        activateInEngine()
        focusRenderer()
        return true
    }

    /// AppKit sends keys to the renderer inside the engine's page view. Rejecting focus on
    /// the wrapper left the window itself as first responder until the user clicked the page.
    func focusRenderer() {
        guard let window, let content = page.view, content.window === window else { return }
        page.focus?()
        if let focused = window.firstResponder as? NSView, focused.isDescendant(of: content) { return }
        if let widget = rendererView { window.makeFirstResponder(widget) }
    }

    private var rendererView: NSView? {
        page.view?.subviews.first { !$0.isHidden && ArdiaCore.pageViewStatics?.isPageView?($0) == true }
    }
    /// The page has its renderer's view in the window: keys can go there.
    var canFocusRenderer: Bool { window != nil && rendererView?.window === window }

    override var acceptsFirstResponder: Bool { page.view != nil }

    override func layout() {
        super.layout()
        if window != nil, !isHiddenOrHasHiddenAncestor { attachPageView() }
    }

    // MARK: State (KVO-compliant, from the Chromium tab)

    override var url: URL? { currentURL }
    override var title: String? { currentTitle }
    override var isLoading: Bool { pageLoading }
    override var estimatedProgress: Double { progress }
    override var canGoBack: Bool { back }
    override var canGoForward: Bool { forward }
    override var hasOnlySecureContent: Bool { secure }
    override var themeColor: NSColor? { theme }
    override var serverTrust: SecTrust? { nil }   // Tab.security asks `chromiumIsSecure` instead

    /// The page is https with a valid certificate and nothing insecure (the engine's security state).
    var chromiumIsSecure: Bool { secure }

    private func set<T: Equatable>(_ key: String, _ value: T, _ storage: ReferenceWritableKeyPath<ChromiumWebView, T>, notify: Bool) {
        guard self[keyPath: storage] != value else { return }
        if notify { willChangeValue(forKey: key) }
        self[keyPath: storage] = value
        if notify { didChangeValue(forKey: key) }
    }

    fileprivate func syncAll(notify: Bool = true) {
        syncURL(notify: notify)
        syncTitle(notify: notify)
        syncNavigation(notify: notify)
        syncProgress(notify: notify)
        syncSecurity(notify: notify)
    }

    fileprivate func syncURL(notify: Bool = true) {
        let text = page.url ?? ""
        let url = text.isEmpty || text == "about:blank" && currentURL == nil ? nil : reported(text)
        let changed = url != currentURL
        set("URL", url, \.currentURL, notify: notify)
        if changed, notify, let url { onAddressChange?(url) }
    }

    /// Kite's own page shown for an address (`loadSimulatedRequest`, the "page crashed" page): Chromium has it
    /// as a `data:` address. Only that exact page is reported, saved and reloaded under the address it is for.
    private var simulated: (data: String, url: URL)?

    private func reported(_ text: String) -> URL? {
        if let simulated, simulated.data == text { return simulated.url }
        return URL(string: text)
    }

    /// The page's address changed (Tab moves the tab to WebKit when the new site belongs there).
    var onAddressChange: ((URL) -> Void)?

    fileprivate func syncTitle(notify: Bool = true) {
        let title = page.title ?? ""
        set("title", title as String?, \.currentTitle, notify: notify)
    }

    fileprivate func syncNavigation(notify: Bool = true) {
        set("canGoBack", page.canGoBack ?? false, \.back, notify: notify)
        set("canGoForward", page.canGoForward ?? false, \.forward, notify: notify)
    }

    fileprivate func syncProgress(notify: Bool = true) {
        set("estimatedProgress", page.progress ?? (pageLoading ? 0.1 : 1), \.progress, notify: notify)
    }

    fileprivate func syncSecurity(notify: Bool = true) {
        let info = page.securityInfo ?? [:]
        let level = (info["level"] as? String) ?? (info["securityLevel"] as? String) ?? ""
        let isSecure = currentURL?.scheme == "https" && (level.isEmpty ? true : ["secure", "SECURE", "secure_with_policy_installed_cert"].contains(level))
        set("hasOnlySecureContent", isSecure, \.secure, notify: notify)
    }

    fileprivate func syncTheme() {
        let color = (page.themeColor ?? nil).flatMap { NSColor(cssHex: $0) }
        guard color != theme else { return }
        willChangeValue(forKey: "themeColor")
        theme = color
        didChangeValue(forKey: "themeColor")
    }

    // MARK: Navigation events → navigation delegate

    fileprivate func loadingChanged() {
        let now = page.loading ?? false
        guard now != pageLoading else { syncProgress(); return }
        if now {
            failedLoad = false
            set("loading", true, \.pageLoading, notify: true)
            navigationDelegate?.webView?(self, didStartProvisionalNavigation: nil)
        } else {
            syncURL()
            set("loading", false, \.pageLoading, notify: true)
            syncProgress()
            if !failedLoad { navigationDelegate?.webView?(self, didFinish: nil) }
        }
        syncProgress()
    }

    fileprivate func committed() {
        syncURL()
        syncTitle()
        syncNavigation()
        syncSecurity()
        committedOnce = true
        documentNumber += 1
        if let window, !isHiddenOrHasHiddenAncestor {
            attachPageView()
            // A cross-site commit can replace the focused widget and leave AppKit with
            // just the window. Never take focus from an editor or a different pane.
            if window.firstResponder === self || (window.firstResponder === window &&
                KeyboardFocus.controller(for: window)?.keyboardPage === self) {
                focusRenderer()
            }
        }
        navigationDelegate?.webView?(self, didCommit: nil)
        // Chromium keeps the previous document on screen until the new one paints (paint holding), so a commit is
        // what WebKit's first visually non-empty layout is to Tab: the window may show this view without a blank.
        (navigationDelegate as? TabWebDelegate)?._webView(self, renderingProgressDidChange: WebKitPrivate.firstVisuallyNonEmptyLayout)
        runLateScripts()
    }

    fileprivate func failed(url: String, code: Int32, description: String) {
        failedLoad = true
        let error = NSError(domain: NSURLErrorDomain, code: Self.urlErrorCode(chromium: Int(code)), userInfo: [
            NSLocalizedDescriptionKey: description,
            NSURLErrorFailingURLStringErrorKey: url,
            NSURLErrorFailingURLErrorKey: URL(string: url) as Any,
            "KiteChromiumErrorCode": Int(code),
        ])
        if committedOnce, currentURL?.absoluteString == url {
            navigationDelegate?.webView?(self, didFail: nil, withError: error)
        } else {
            navigationDelegate?.webView?(self, didFailProvisionalNavigation: nil, withError: error)
        }
    }

    /// Chromium's net error codes (net/base/net_error_list.h) as NSURLError codes Kite's handlers know.
    static func urlErrorCode(chromium code: Int) -> Int {
        switch code {
        case -3: NSURLErrorCancelled                                   // ERR_ABORTED
        case -7, -118: NSURLErrorTimedOut                              // ERR_TIMED_OUT, CONNECTION_TIMED_OUT
        case -105, -137: NSURLErrorCannotFindHost                      // NAME_NOT_RESOLVED, NAME_RESOLUTION_FAILED
        case -106: NSURLErrorNotConnectedToInternet                    // INTERNET_DISCONNECTED
        case -102, -104: NSURLErrorCannotConnectToHost                 // CONNECTION_REFUSED, CONNECTION_FAILED
        case -100, -101: NSURLErrorNetworkConnectionLost               // CONNECTION_CLOSED, RESET
        case -200: NSURLErrorServerCertificateUntrusted                // CERT_COMMON_NAME_INVALID
        case -201: NSURLErrorServerCertificateNotYetValid              // CERT_DATE_INVALID
        case -202: NSURLErrorServerCertificateHasUnknownRoot           // CERT_AUTHORITY_INVALID
        case -207, -208...(-203): NSURLErrorServerCertificateUntrusted
        case -20: NSURLErrorCancelled                                  // BLOCKED_BY_CLIENT (the blocker)
        default: NSURLErrorUnknown
        }
    }

    // MARK: Loading

    override func load(_ request: URLRequest) -> WKNavigation? {
        guard let url = request.url else { return nil }
        page.loadURL?(url.absoluteString, userInitiated: true)
        expectLoad(url)
        return nil
    }

    private func expectLoad(_ url: URL) {
        // Reported at once, as WebKit does for a load the app started (the address bar shows it).
        if !pageLoading {
            set("loading", true, \.pageLoading, notify: true)
            navigationDelegate?.webView?(self, didStartProvisionalNavigation: nil)
        }
    }

    override func loadHTMLString(_ string: String, baseURL: URL?) -> WKNavigation? {
        page.loadURL?(Self.dataURL(string), userInitiated: false)
        return nil
    }

    private static func dataURL(_ html: String) -> String {
        "data:text/html;charset=utf-8;base64,\(Data(html.utf8).base64EncodedString())"
    }

    override func loadSimulatedRequest(_ request: URLRequest, responseHTML string: String) -> WKNavigation {
        if let url = request.url { simulated = (Self.dataURL(string), url) }
        _ = loadHTMLString(string, baseURL: request.url)
        return super.loadSimulatedRequest(URLRequest(url: URL(string: "about:blank")!), responseHTML: "")   // never shown
    }

    override func reload() -> WKNavigation? {
        if let simulated, page.url == simulated.data { return load(URLRequest(url: simulated.url)) }
        page.reload?()
        return nil
    }
    override func reloadFromOrigin() -> WKNavigation? {
        if let simulated, page.url == simulated.data { return load(URLRequest(url: simulated.url)) }
        page.reloadIgnoringCache?()
        return nil
    }
    override func stopLoading() { page.stop?() }
    override func goBack() -> WKNavigation? { page.goBack?(); return nil }
    override func goForward() -> WKNavigation? { page.goForward?(); return nil }

    /// Back (negative) or forward in the tab's history.
    func go(offset: Int) { page.goToOffset?(Int32(offset)) }

    /// The tab's history: url, title, and which entry is current.
    var navigationEntries: [(url: URL, title: String, current: Bool)] {
        (page.navigationEntries ?? []).compactMap { entry in
            guard let text = entry["url"] as? String, let url = reported(text) else { return nil }
            return (url, entry["title"] as? String ?? "", entry["current"] as? Bool ?? false)
        }
    }

    // A Navigation API key survives a native clone and distinguishes repeated visits
    // to the same URL. Keep at most one history list of offsets, only in this tab.
    private var positions: [(key: String, point: [Double])] = []

    func carryScrollPositions(from source: ChromiumWebView) {
        positions = source.positions
    }

    func rememberPosition(_ value: Any?) {
        guard let result = value as? [Any], result.count == 3, let key = result[0] as? String,
              let x = result[1] as? Double, let y = result[2] as? Double else { return }
        positions.removeAll { $0.key == key }
        if positions.count >= 50 { positions.removeFirst() }
        positions.append((key, [x, y]))
    }

    // MARK: Session state

    override var interactionState: Any? {
        get { ChromiumTabState.encode(entries: navigationEntries) }
        set {
            guard let data = newValue as? Data, let state = ChromiumTabState.decode(data) else { return }
            ChromiumTabState.restore(state, into: self)
        }
    }

    // MARK: JavaScript

    override func evaluateJavaScript(_ javaScriptString: String, completionHandler: (@MainActor @Sendable (Any?, (any Error)?) -> Void)? = nil) {
        Task { @MainActor in
            do {
                let value = try await evaluatePage(expression: javaScriptString, awaitPromise: false)
                completionHandler?(value, nil)
            } catch {
                completionHandler?(nil, error)
            }
        }
    }

    // The Swift `evaluateJavaScript(_:in:in:)` and `callAsyncJavaScript` (and their async forms) call these.
    override func __evaluateJavaScript(_ javaScriptString: String, inFrame frame: WKFrameInfo?, in contentWorld: WKContentWorld,
                                       completionHandler: (@MainActor @Sendable (Any?, (any Error)?) -> Void)? = nil) {
        let completionHandler = completionHandler.map { done in { (result: Result<Any, any Error>) in
            switch result { case .success(let value): done(value, nil); case .failure(let error): done(nil, error) }
        } }
        Task { @MainActor in
            do {
                let world = PageWorld(contentWorld)
                let value: Any?
                if world.isPage {
                    value = try await evaluatePage(expression: javaScriptString, awaitPromise: false)
                } else {
                    // Kite's worlds run function bodies (the bridge extension's content scripts): the script goes
                    // through a global eval there, so its completion value comes back as in WebKit (a favicon's
                    // address, a reader's text …; it used to be null). Isolated worlds aren't under the page's CSP.
                    value = try await callAsync("return (0, eval)(\(ChromiumScripts.json(javaScriptString)));",
                                                arguments: [:], frame: nil, world: world)
                }
                completionHandler?(.success(value ?? NSNull()))
            } catch {
                completionHandler?(.failure(error))
            }
        }
    }

    override func __callAsyncJavaScript(_ functionBody: String, arguments: [String: Any]?, inFrame frame: WKFrameInfo?,
                                        in contentWorld: WKContentWorld,
                                        completionHandler: (@MainActor @Sendable (Any?, (any Error)?) -> Void)? = nil) {
        let arguments = arguments ?? [:]
        let completionHandler = completionHandler.map { done in { (result: Result<Any, any Error>) in
            switch result { case .success(let value): done(value, nil); case .failure(let error): done(nil, error) }
        } }
        Task { @MainActor in
            do {
                let value = try await callAsync(functionBody, arguments: arguments, frame: nil, world: PageWorld(contentWorld))
                completionHandler?(.success(value ?? NSNull()))
            } catch {
                completionHandler?(.failure(error))
            }
        }
    }

    /// `callAsyncJavaScript` for Chromium: the page's world runs through the DevTools protocol (not subject to
    /// the page's CSP), Kite's worlds through the bridge extension in the frame's isolated world.
    func callAsync(_ body: String, arguments: [String: Any], frame: PageFrame?, world: PageWorld, timeout: TimeInterval = 30) async throws -> Any? {
        thawForCall()
        if world.isPage {
            let names = arguments.keys.sorted()
            let values = names.map { ChromiumBridge.jsonSafe(arguments[$0]) }
            let expression = "(async function (\(names.joined(separator: ", "))) {\n\(body)\n}).apply(null, \(ChromiumScripts.json(values)))"
            return try await evaluatePage(expression: expression, awaitPromise: true, timeout: timeout)
        }
        guard let tabId = page.tabId else { throw PageScriptError.failed("The tab is gone") }
        var frameId = 0
        if case .chromium(let id?, _) = frame { frameId = id }
        return try await ChromiumBridge.shared.executeIsolated(tab: tabId, frame: frameId, body: body, arguments: arguments, timeout: timeout)
    }

    /// Runs `expression` in the main frame's main world through DevTools (`Runtime.evaluate`).
    func evaluatePage(expression: String, awaitPromise: Bool, timeout: TimeInterval = 30) async throws -> Any? {
        let result = try await devTools("Runtime.evaluate", [
            "expression": expression, "returnByValue": true, "awaitPromise": awaitPromise,
            "userGesture": true, "allowUnsafeEvalBlockedByCSP": true,
        ], timeout: timeout)
        if let exception = result["exceptionDetails"] as? [String: Any] {
            let text = ((exception["exception"] as? [String: Any])?["description"] as? String)
                ?? (exception["text"] as? String) ?? "JavaScript exception"
            throw PageScriptError.failed(text)
        }
        let value = (result["result"] as? [String: Any])?["value"]
        return value
    }

    /// One DevTools protocol call on this tab.
    func devTools(_ method: String, _ params: [String: Any] = [:], timeout: TimeInterval = 30) async throws -> [String: Any] {
        thawForCall()
        return try await withCheckedThrowingContinuation { continuation in
            guard let call = page.devToolsCall else {
                continuation.resume(throwing: PageScriptError.unsupported("DevTools calls"))
                return
            }
            call(method, params, timeout) { result, error in
                if let error { continuation.resume(throwing: PageScriptError.failed(error)) }
                else { continuation.resume(returning: result ?? [:]) }
            }
        }
    }

    // MARK: Scripts added to this tab after it was made

    private func runLateScripts() {
        let global = ChromiumScripts.globalSources
        let late = configuration.userContentController.userScripts.filter { !global.contains($0.source) }
        for script in late where script.injectionTime == .atDocumentStart {
            let world = script.kiteWorld
            Task { @MainActor in
                _ = try? await callAsync(script.source, arguments: [:], frame: nil, world: world)
            }
        }
        // These scripts and their handlers belong to the tab, including when Performance
        // was enabled after launch. Run together, once the links exist, as in WebKit.
        let links = late.filter {
            ($0.source == LinkPreload.chromiumScript && Predict.mode.preloads) ||
            ($0.source == LinkNetScript.loader && Predict.mode.learns)
        }
        guard !links.isEmpty, let id = page.tabId else { return }
        let body = links.map(\.source).joined(separator: "\n")
        Task { @MainActor [weak self] in
            _ = try? await ChromiumBridge.shared.executeIsolated(tab: id, frame: 0, atDocumentEnd: true,
                                                                 body: body, arguments: [:])
            // The pointer may already be on a link while the document is finishing.
            if let self, Preloader.instance?.watchedLinks(in: self).isEmpty == false { LinkPreload.watch(self) }
        }
    }

    // MARK: Frame settings and modifier-clicks

    /// Only advertise actions this tab can perform. In particular, Option must
    /// still download normally when splits are off or all four panes are occupied.
    private var frameSettings: [String: Bool] {
        var settings = ["fullscreenKey": PageFullscreen.shared.shortcutEnabled]
        guard let window, let tab = kiteTab, tab.webView === self, let model = tab.owner,
              tab.agentClient == nil, !model.isAgentTab(tab), !AgentHeadless.isAgentModel(model),
              !Preloader.isHidden(tab) else { return settings }
        settings["little"] = true
        guard model.allTabs.contains(tab) else { return settings }
        settings["peek"] = model.showPeek != nil
        settings["split"] = SplitManager.optionClickSplits && model.openLinkInSplit != nil
            && KeyboardFocus.controller(for: window)?.splitsIfLoaded?.canAddPane != false
        return settings
    }

    private var sentFrameSettings: [String: Bool]?

    /// A hidden page was adopted, a split changed, or the preference changed.
    func refreshFrameSettings() {
        guard window != nil, let sentFrameSettings, let id = page.tabId else { return }
        let settings = frameSettings
        guard settings != sentFrameSettings else { return }
        self.sentFrameSettings = settings
        Task { @MainActor in
            _ = try? await ChromiumBridge.shared.executeIsolated(tab: id, frame: nil, allFrames: true,
                body: "window.__kiteApplySettings?.(settings)", arguments: ["settings": settings])
        }
    }

    private func openModifiedLink(_ body: Any) {
        guard let info = body as? [String: String], let action = info["action"], frameSettings[action] == true,
              let href = info["href"], let url = URL(string: href), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let tab = kiteTab, let model = tab.owner else { return }
        switch action {
        case "split": _ = model.openLinkInSplit?(tab, url)
        case "little": LittleWindowController.open(url, from: tab, in: model)
        case "peek":
            let peek = Tab(url: url, isPrivate: tab.isPrivate)
            peek.owner = model
            model.showPeek?(peek, tab)
        default: break
        }
    }

    // MARK: Messages from the page

    /// Hands `message` to the handler registered for its name on this tab's controller. `isolated`: it came from
    /// Kite's isolated world (the bridge extension), so only isolated-world handlers take it; otherwise from
    /// the page's world (the engine's page script), only page-world handlers.
    func deliver(_ message: PageMessage, isolated: Bool, reply: @escaping @MainActor (Any?, String?) -> Void) {
        if isolated, message.name == "kiteFrameSettings" {
            sentFrameSettings = frameSettings
            reply(sentFrameSettings, nil)
            return
        }
        if isolated, message.name == "kiteModifiedLink" {
            openModifiedLink(message.body)
            reply(nil, nil)
            return
        }
        if isolated, message.isMainFrame, message.name == "kiteHistoryPosition" {
            if let key = message.body as? String, let index = positions.firstIndex(where: { $0.key == key }) {
                reply(positions.remove(at: index).point, nil)
            } else {
                rememberPosition(message.body)
                reply(nil, nil)
            }
            return
        }
        guard let controller = configuration.userContentController as? KiteUserContentController,
              let entry = controller.handlers[message.name], entry.world.isPage != isolated else {
            reply(nil, "No handler")
            return
        }
        let routed = PageMessage(name: message.name, body: message.body, world: entry.world, isMainFrame: message.isMainFrame,
                                 origin: message.origin, frame: message.frame, webView: self)
        routed.documentURL = message.documentURL
        guard let receiver = entry.handler as? PageMessageReceiver else {
            reply(nil, "Handler \(message.name) doesn't take Chromium messages yet")
            return
        }
        Task { @MainActor in
            do { reply(try await receiver.receive(routed), nil) }
            catch { reply(nil, error.localizedDescription) }
        }
    }

    fileprivate func pageMessage(kind: String, json: String, frame: String, main: Bool, origin: String) {
        guard kind == "kite.msg", let data = json.data(using: .utf8),
              let item = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let name = item["name"] as? String else { return }
        let message = PageMessage(name: name, body: item["body"] ?? NSNull(), world: .page, isMainFrame: main,
                                  origin: PageOrigin(string: origin), frame: .chromium(extensionFrameId: main ? 0 : nil, engineFrame: frame),
                                  webView: self)
        let id = item["id"] as? NSNumber
        let wantsReply = item["reply"] as? Bool ?? false
        deliver(message, isolated: false) { [weak self] value, error in
            guard wantsReply, let self, let id else { return }
            var answer: [String: Any] = ["id": id, "value": ChromiumBridge.jsonSafe(value)]
            if let error { answer["error"] = error }
            self.page.callFrame?(frame, kind: "kite.reply", json: ChromiumScripts.json(answer))
        }
    }

    // MARK: Snapshots, zoom, media, find

    override func takeSnapshot(with configuration: WKSnapshotConfiguration?, completionHandler: @escaping @MainActor @Sendable (NSImage?, (any Error)?) -> Void) {
        let size = bounds.size
        let rect = configuration?.rect ?? .null
        let width = CGFloat(configuration?.snapshotWidth?.doubleValue ?? 0)
        let finish: @MainActor @Sendable (CGImage?, (any Error)?) -> Void = { image, error in
            guard let image else { completionHandler(nil, error); return }
            // A full frame in device pixels: reading it back and scaling it is no work for the main thread.
            Task { @MainActor in
                let picture = await Task.detached(priority: .userInitiated) { SnapshotPicture(image: Self.snapshot(image, size: size, rect: rect, width: width)) }.value
                completionHandler(picture.image, nil)
            }
        }
        // The compositor's last frame (instant); a page that isn't on screen has none: DevTools draws one.
        guard let copy = page.copyPicture else { captureWithDevTools(finish); return }
        copy(5) { [weak self] image in
            MainActor.assumeIsolated {
                if let image { finish(image, nil); return }
                guard let self else { completionHandler(nil, PageScriptError.failed("The tab is gone")); return }
                self.captureWithDevTools(finish)
            }
        }
    }

    // Both Chromium paths return a full frame in device pixels. The window margins
    // and sidebar ask for just the page edge, in view points with a top-left origin.
    private struct SnapshotPicture: @unchecked Sendable { let image: NSImage? }   // made for one receiver, never changed

    private nonisolated static func snapshot(_ image: CGImage, size: CGSize, rect: CGRect, width: CGFloat) -> NSImage? {
        guard size.width > 0, size.height > 0 else { return NSImage(cgImage: image, size: .zero) }
        let bounds = CGRect(origin: .zero, size: size)
        let area = rect.isNull ? bounds : rect.intersection(bounds)
        guard !area.isEmpty else { return nil }
        let scale = CGAffineTransform(scaleX: CGFloat(image.width) / size.width, y: CGFloat(image.height) / size.height)
        guard var crop = area == bounds ? image : image.cropping(to: area.applying(scale).integral) else { return nil }
        let factor = width > 0 ? width / area.width : 1
        let output = CGSize(width: area.width * factor, height: area.height * factor)
        if factor < 1, let context = CGContext(data: nil, width: max(1, Int((output.width * scale.a).rounded())),
                                              height: max(1, Int((output.height * scale.d).rounded())), bitsPerComponent: 8,
                                              bytesPerRow: 0, space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            context.interpolationQuality = .high
            context.draw(crop, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
            crop = context.makeImage() ?? crop
        }
        return NSImage(cgImage: crop, size: output)
    }

    private func captureWithDevTools(_ completionHandler: @escaping @MainActor @Sendable (CGImage?, (any Error)?) -> Void) {
        Task { @MainActor in
            do {
                let result = try await devTools("Page.captureScreenshot", ["format": "png", "fromSurface": true], timeout: 10)
                guard let base64 = result["data"] as? String, let data = Data(base64Encoded: base64),
                      let image = NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                else { throw PageScriptError.failed("No picture") }
                completionHandler(image, nil)
            } catch {
                completionHandler(nil, error)
            }
        }
    }

    override var pageZoom: CGFloat {
        get { CGFloat(page.zoomFactor ?? 1) }
        set { ArdiaCore.set(pageObject, "zoomFactor", Double(newValue)) }
    }

    override var customUserAgent: String? {
        didSet {
            let agent = customUserAgent ?? ""
            Task { @MainActor in _ = try? await devTools("Emulation.setUserAgentOverride", ["userAgent": agent]) }
        }
    }

    override func pauseAllMediaPlayback(completionHandler: (@MainActor @Sendable () -> Void)? = nil) {
        Task { @MainActor in
            _ = try? await evaluatePage(expression: "document.querySelectorAll('video,audio').forEach(m => m.pause())", awaitPromise: false)
            completionHandler?()
        }
    }

    /// A page out of every window that nobody opened yet (a hidden preload, a tab woken ahead of time) is muted
    /// and plays nothing audible; the engine's freezing policy holds the rest once it is eligible. Nothing to do here
    /// (it used to freeze the page, which stopped a preload's load).
    override func setAllMediaPlaybackSuspended(_ suspended: Bool, completionHandler: (@MainActor @Sendable () -> Void)? = nil) {
        completionHandler?()
    }

    /// Preconnect's `_preconnectToServer:` (WebKit SPI, which this view would otherwise send to WebKit's network
    /// process): Chromium's own preconnect, from a page of Kite's (ChromiumPreload.preconnect).
    @objc(_preconnectToServer:) func kitePreconnect(toServer url: URL) {
        ChromiumPreload.preconnect(url, isPrivate: isPrivatePage)
    }

    var isAudible: Bool { page.audible ?? false }

    /// The page started or stopped playing sound, or was muted or unmuted (`tabDidChangeAudio:`).
    var onAudioChanged: ((_ audible: Bool) -> Void)?
    /// A video of the page entered or left picture in picture (`tab:didChangePictureInPicture:`).
    var onPictureInPicture: ((_ active: Bool) -> Void)?
    private(set) var isInPictureInPicture = false
    private var lastAudible = false

    fileprivate func audioChanged() {
        let audible = isAudible
        guard audible != lastAudible else { return }
        lastAudible = audible
        onAudioChanged?(audible)
    }

    /// The page uses the camera, the microphone or shares the screen (`tab:didChangeMediaAccess:`). WebKit's own page
    /// behind this view never does, so its properties answer for the Chromium page (TabLifecycle never sleeps such a tab).
    private var usesCamera = false, usesMicrophone = false
    private(set) var sharesScreen = false
    override var cameraCaptureState: WKMediaCaptureState { usesCamera ? .active : .none }
    override var microphoneCaptureState: WKMediaCaptureState { usesMicrophone ? .active : .none }

    fileprivate func mediaAccessChanged(_ access: [String: Any]) {
        let isOn = { (key: String) in (access[key] as? NSNumber)?.boolValue ?? false }
        for key in ["cameraCaptureState", "microphoneCaptureState"] { willChangeValue(forKey: key) }
        (usesCamera, usesMicrophone, sharesScreen) = (isOn("camera"), isOn("microphone"), isOn("screen"))
        for key in ["microphoneCaptureState", "cameraCaptureState"] { didChangeValue(forKey: key) }
    }

    fileprivate func pictureInPictureChanged(active: Bool) {
        isInPictureInPicture = active
        onPictureInPicture?(active)
    }

    /// Toggles picture in picture: leaves it when a video is in it, else puts the page's playing (or largest) video in
    /// it (the engine picks the video, as Chrome's "Enter picture in picture"). `completion(true)` when it opened.
    func togglePictureInPicture(completion: ((Bool) -> Void)? = nil) {
        if isInPictureInPicture {
            page.exitPictureInPicture?()
            completion?(false)
            return
        }
        guard let enter = page.enterPictureInPicture else { completion?(false); return }
        enter(ProcessInfo.processInfo.systemUptime) { _, opened in
            MainActor.assumeIsolated { completion?(opened) }
        }
    }

    var isMuted: Bool {
        get { page.muted ?? false }
        set { ArdiaCore.set(pageObject, "muted", newValue) }
    }

    /// Finds `text` in the page (Chromium's find, with its highlight); matches arrive through `onFindResult`.
    func find(_ text: String, forward: Bool) { page.find?(text, forward: forward) }
    func stopFinding() { page.stopFinding?() }
    var onFindResult: ((_ count: Int, _ active: Int, _ final: Bool) -> Void)?

    /// A PDF of the page (DevTools `Page.printToPDF`).
    func pdfData() async throws -> Data {
        let result = try await devTools("Page.printToPDF", ["printBackground": true, "preferCSSPageSize": true], timeout: 60)
        guard let base64 = result["data"] as? String, let data = Data(base64Encoded: base64) else {
            throw PageScriptError.failed("No PDF")
        }
        return data
    }

    // MARK: From the engine

    fileprivate func statusText(_ text: String) {
        onStatusText?(text)
        ChromiumPreload.statusText(text, in: self)   // the hovered link: status, preconnect and hover preloading
    }

    /// The link under the pointer changed ("" when it left one): the engine's status text.
    var onStatusText: ((String) -> Void)?
    /// The page asked for a link to an app (mailto:, zoommtg: …), with or without a user gesture.
    var onAppURL: ((URL, Bool) -> Void)?
    /// The tab's renderer process ended (crash or the system reclaiming memory).
    var onRendererGone: ((String) -> Void)?
    /// The engine blocked `count` requests in this document (the ad blocker).
    var onBlockedRequests: ((Int, String) -> Void)?
    /// A navigation turned into a download of `url`.
    var onDownload: ((URL) -> Void)?
    /// The page closed the tab (`window.close()`), or the engine did.
    var onClose: (() -> Void)?
    /// The page went in or out of full screen.
    var onFullscreen: ((Bool) -> Void)?
    /// The page opened a file chooser (`mode`, `mainFrame`, `origin`): the paths to answer with, [] to cancel,
    /// nil for the engine's own chooser. Agents' uploads are answered before this (ChromiumAgent).
    var onFileChooser: (([String: Any]) -> [String]?)?

    /// What a WebKit tab's delegates hear for the same events (Tab / TabWebDelegate handle them unchanged).
    private func installDefaultCallbacks() {
        onClose = { [weak self] in
            guard let self, !self.closeReported else { return }
            self.closeReported = true
            self.uiDelegate?.webViewDidClose?(self)
        }
        onRendererGone = { [weak self] _ in
            guard let self else { return }
            self.navigationDelegate?.webViewWebContentProcessDidTerminate?(self)
        }
        onAppURL = { [weak self] url, userGesture in
            guard let self, userGesture else { return }
            ExternalAppPrompt.open(url, site: self.currentURL?.host ?? "", in: self.window, isPrivate: self.isPrivatePage)
        }
        onFullscreen = { [weak self] entering in
            // The page's element alone fills the screen, in Kite's fullscreen window as for WebKit pages (it used to
            // put the whole Kite window, sidebar and toolbar included, in a full-screen Space).
            guard let self else { return }
            PageFullscreen.shared.chromiumFullscreenChanged(self, entering: entering)
        }
    }

    private var closeReported = false

    /// Receives the Chromium tab's delegate calls (ArdiaCoreTabDelegate) and passes them to its view.
    @MainActor
    private final class TabReceiver: NSObject {
        weak var owner: ChromiumWebView?

        @objc func tabDidChangeTitle(_ tab: AnyObject) { owner?.syncTitle() }
        @objc func tabDidChangeURL(_ tab: AnyObject) { owner?.syncURL() }
        @objc func tabDidChangeLoading(_ tab: AnyObject) { owner?.loadingChanged() }
        @objc func tabDidChangeProgress(_ tab: AnyObject) { owner?.syncProgress() }
        @objc func tabDidChangeNavigationState(_ tab: AnyObject) { owner?.syncNavigation() }
        @objc func tabDidChangeSecurity(_ tab: AnyObject) { owner?.syncSecurity() }
        @objc func tabDidChangeThemeColor(_ tab: AnyObject) { owner?.syncTheme() }
        @objc func tabDidCommitDocument(_ tab: AnyObject) { owner?.committed() }
        @objc func tabDidChangeFavicon(_ tab: AnyObject) {}
        @objc func tabDidGainFocus(_ tab: AnyObject) {}
        @objc func tabDidChangeAudio(_ tab: AnyObject) { owner?.audioChanged() }
        @objc func tabDidChangeZoom(_ tab: AnyObject) {}
        @objc func tabWillClose(_ tab: AnyObject) { ChromiumRuntime.shared.duringTabChange { owner?.onClose?() } }

        @objc(tab:didReceivePageMessage:json:frame:main:origin:)
        func tab(_ tab: AnyObject, didReceivePageMessage kind: String, json: String, frame: String, main: Bool, origin: String) {
            owner?.pageMessage(kind: kind, json: json, frame: frame, main: main, origin: origin)
        }

        @objc(tab:didFailLoad:code:description:)
        func tab(_ tab: AnyObject, didFailLoad url: String, code: Int32, description: String) {
            owner?.failed(url: url, code: code, description: description)
        }

        @objc(tab:didChangeStatusText:)
        func tab(_ tab: AnyObject, didChangeStatusText text: String) { owner?.statusText(text) }

        @objc(tab:didRequestAppURL:userGesture:)
        func tab(_ tab: AnyObject, didRequestAppURL url: String, userGesture: Bool) {
            guard let url = URL(string: url) else { return }
            owner?.onAppURL?(url, userGesture)
        }

        @objc(tab:rendererGone:code:)
        func tab(_ tab: AnyObject, rendererGone status: String, code: Int32) { owner?.onRendererGone?(status) }

        @objc(tab:didBlockRequests:lastURL:)
        func tab(_ tab: AnyObject, didBlockRequests count: Int32, lastURL: String) {
            owner?.onBlockedRequests?(Int(count), lastURL)
        }

        @objc(tab:navigationBecameDownload:)
        func tab(_ tab: AnyObject, navigationBecameDownload url: String) {
            guard let url = URL(string: url), let owner else { return }
            ChromiumDownloads.shared.noteNavigationDownload(url, in: owner)
            owner.onDownload?(url)
        }

        @objc(tab:didChangePictureInPicture:)
        func tab(_ tab: AnyObject, didChangePictureInPicture state: NSDictionary) {
            owner?.pictureInPictureChanged(active: (state["active"] as? NSNumber)?.boolValue ?? false)
        }

        @objc(tab:didChangeMediaAccess:)
        func tab(_ tab: AnyObject, didChangeMediaAccess access: NSDictionary) {
            owner?.mediaAccessChanged(access as? [String: Any] ?? [:])
        }

        /// The page opened a file chooser: an agent's upload_file files (nil: the engine's own chooser).
        @objc(tab:answerFileChooser:)
        func tab(_ tab: AnyObject, answerFileChooser chooser: [String: Any]) -> [String]? {
            guard let owner else { return nil }
            return ChromiumAgent.answerFileChooser(owner, chooser) ?? owner.onFileChooser?(chooser)
        }

        /// Kite's own items in the page's context menu (no link, image, media or selection under the pointer), before
        /// View Page Source, as WebKit pages have them (PageContextMenu).
        @objc(tab:contextMenuItemsForPage:)
        func tab(_ tab: AnyObject, contextMenuItemsForPage url: String) -> [[String: String]] {
            guard let kiteTab = owner?.kiteTab else { return [] }
            var items: [[String: String]] = []
            if ReaderMode.isAvailable(kiteTab) {
                items.append(["id": "kite.reader", "title": ReaderMode.isActive(kiteTab) ? "Exit Reader Mode" : "Open in Reader Mode"])
            }
            items.append(["id": "kite.readingList", "title": "Add Page to Reading List"])
            return items
        }

        @objc(tab:contextMenuCommand:text:modifiers:)
        func tab(_ tab: AnyObject, contextMenuCommand item: String, text: String, modifiers: NSDictionary) {
            guard let owner else { return }
            switch item {
            case "kite.reader": if let kiteTab = owner.kiteTab { ReaderMode.toggle(kiteTab) }
            case "kite.readingList": if let url = owner.url { ReadingList.shared.add(url: url, title: owner.title ?? "") }
            default: break
            }
        }

        #if DEBUG
        /// Test runs with `--ardia-background` (ChromiumParitySelfTest): the engine hands the context menu it would show
        /// here instead of opening it, and runs the item `menuPick` names (labels without their "&" mnemonics).
        @objc(tab:runContextMenu:)
        func tab(_ tab: AnyObject, runContextMenu menu: NSDictionary) -> NSDictionary? {
            var picked: NSDictionary?
            func labels(_ list: NSArray?, _ path: [Int]) -> [String] {
                (list as? [[String: Any]] ?? []).enumerated().flatMap { index, item -> [String] in
                    let label = (item["label"] as? String ?? "").replacingOccurrences(of: "&", with: "")
                    if picked == nil, let pick = ChromiumWebView.menuPick, label == pick, let id = item["id"] as? NSNumber {
                        picked = ["command": id, "path": path + [index]]
                    }
                    return [label] + labels(item["submenu"] as? NSArray, path + [index])
                }
            }
            ChromiumWebView.lastContextMenu = labels(menu["items"] as? NSArray, [])
            ChromiumWebView.menuPick = nil
            return picked
        }
        #endif

        @objc(tab:didFindMatches:active:final:)
        func tab(_ tab: AnyObject, didFindMatches count: Int32, active: Int32, final: Bool) {
            owner?.onFindResult?(Int(count), Int(active), final)
        }
    }
}

extension NSColor {
    /// "#rrggbb" / "#rgb" / "rgb(r, g, b)" as the engine reports a theme color.
    convenience init?(cssHex text: String) {
        var hex = text.trimmingCharacters(in: .whitespaces)
        if hex.hasPrefix("rgb") {
            let numbers = hex.split(whereSeparator: { !"0123456789.".contains($0) }).compactMap { Double($0) }
            guard numbers.count >= 3 else { return nil }
            self.init(srgbRed: numbers[0] / 255, green: numbers[1] / 255, blue: numbers[2] / 255, alpha: numbers.count > 3 ? numbers[3] : 1)
            return
        }
        if hex.hasPrefix("#") { hex.removeFirst() }
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat((value >> 16) & 0xff) / 255, green: CGFloat((value >> 8) & 0xff) / 255,
                  blue: CGFloat(value & 0xff) / 255, alpha: 1)
    }
}
