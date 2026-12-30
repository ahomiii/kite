import AppKit
import WebKit

/// Kite's first-run welcome (kite://welcome). The full setup runs in the browser window
/// itself (`OnboardingOverlay`): it fills the window over the real chrome, the choices it
/// offers (layout and colors) apply to that chrome, and at the end it dissolves
/// while the chrome assembles into place (OnboardingReveal.swift).
///
/// The import flow alone (`showImport`) keeps its small window (`OnboardingWindowHost`):
/// File ▸ Import From, the command bar, Settings ▸ Import and the new-tab card land there.
///
/// Shown once per `version` on a normal launch (never headless, in benchmarks or in
/// test runs with their own data folder, unless `-KiteOnboarding YES` asks for it),
/// re-opened from the app menu (Welcome to Kite…) or Settings (Run setup again…). Costs one
/// defaults read at launch; nothing else is created unless it is shown, and the web content
/// process goes away when it closes.
@MainActor
enum Onboarding {
    /// Bump to show the welcome again to everyone after a major change. Still 3 with the
    /// in-window setup of December 2026: people who went through setup keep their browser
    /// as it is (Run setup again… shows the new one).
    static let version = 3
    static let termsVersion = "2026-12-08"
    static var hasAcceptedTerms: Bool { UserDefaults.standard.string(forKey: "acceptedTermsVersion") == termsVersion }
    static let completedKey = "onboardingCompletedVersion"
    static let dismissedKey = "onboardingDismissedVersion"

    enum Mode: String { case full, `import` }

    private(set) static var controller: OnboardingHost?

    /// The open welcome or import window (self-tests, menu validation).
    static var current: OnboardingHost? { controller }

    /// The setup shown over `window`, if any.
    static func overlay(on window: NSWindow?) -> OnboardingOverlay? {
        guard let overlay = controller as? OnboardingOverlay, window != nil, overlay.window === window else { return nil }
        return overlay
    }

    // MARK: Launch

    /// Where the launch decision is taken: the run's kind and the stored flag.
    struct LaunchContext {
        var background: Bool
        var headless: Bool
        var benchmark: Bool
        var ownDataFolder: Bool
        /// `-KiteOnboarding YES`: apply the first-run rule even in a test run.
        var requested: Bool
        var completedVersion: Int
        var dismissedVersion: Int = 0

        @MainActor static var current: LaunchContext {
            LaunchContext(background: AppDelegate.isTestBackground, headless: AgentHeadless.requested,
                          benchmark: Bench.enabled, ownDataFolder: AppPaths.isOverridden,
                          requested: LaunchArguments.bool("KiteOnboarding"),
                          completedVersion: UserDefaults.standard.integer(forKey: completedKey),
                          dismissedVersion: UserDefaults.standard.integer(forKey: dismissedKey))
        }
    }

    /// Shown on the first normal launch only; agents (headless) and benchmarks never
    /// see it, test runs only when they ask for it.
    static func shouldShowAtLaunch(_ context: LaunchContext) -> Bool {
        guard max(context.completedVersion, context.dismissedVersion) < version, !context.headless, !context.benchmark else { return false }
        if context.requested { return true }
        return !context.background && !context.ownDataFolder
    }

    /// The launch decision was taken (by the first browser window, or after launch).
    private static var launchHandled = false

    /// Features.didFinishLaunching (after the first window is on screen): the welcome
    /// normally came with that window already (`chromeInstalled`).
    static func didFinishLaunching() {
        guard !launchHandled else { return }
        launchHandled = true
        guard controller == nil, shouldShowAtLaunch(.current) else { return }
        show(mode: .full, firstLaunch: true)
    }

    /// BrowserWindowController.installChrome: the setup stays above a new chrome (a layout
    /// switch), and the first window of a first launch gets it before it is on screen, so the
    /// browser never shows before the welcome.
    static func chromeInstalled(_ browser: BrowserWindowController) {
        if let overlay = controller as? OnboardingOverlay, overlay.browser === browser {
            overlay.chromeInstalled()
            return
        }
        guard !launchHandled, controller == nil, eligible(browser) else { return }
        launchHandled = true
        guard shouldShowAtLaunch(.current) else { return }
        attach(to: browser, firstLaunch: true)
    }

    /// A window the user browses in (not private, not an agent's).
    private static func eligible(_ browser: BrowserWindowController) -> Bool {
        !browser.model.isPrivate && !AgentHeadless.isAgentModel(browser.model) && !AgentHeadless.isHiddenWindow(browser.window)
    }

    /// The user finished or closed the welcome: not shown at launch again.
    static func markCompleted() {
        UserDefaults.standard.set(version, forKey: completedKey)
        ImportAssistant.markHandled()
    }

    static var isCompleted: Bool { UserDefaults.standard.integer(forKey: completedKey) >= version }

    /// A brand-new install starts in the Vertical layout and in Performance (the setup shows both
    /// picked). Stored, not registered: whoever used Kite before without choosing keeps what they had.
    static func applyFirstRunDefaults() {
        let defaults = UserDefaults.standard, context = LaunchContext.current
        guard shouldShowAtLaunch(context), context.completedVersion == 0, context.dismissedVersion == 0,
              defaults.string(forKey: "acceptedTermsVersion") == nil else { return }
        if !hasStored("interface") { Preferences.shared.interface = .arc }
        if !hasStored(PerformanceMode.defaultsKey) { Preferences.shared.performanceMode = .performance }
    }

    /// The user (or a first run) set `key`: registered defaults don't count.
    private static func hasStored(_ key: String) -> Bool {
        let defaults = UserDefaults.standard
        return defaults.persistentDomain(forName: IsolatedDefaults.domainName)?[key] != nil
            || defaults.volatileDomain(forName: UserDefaults.argumentDomain)[key] != nil
    }

    // MARK: Showing

    /// The whole welcome, from the first step.
    static func show() { show(mode: .full, firstLaunch: false) }

    /// The import flow alone; `browser` (a catalog key such as "chrome", "safari")
    /// preselects that browser's profiles.
    static func showImport(browser: String? = nil) {
        if let controller, controller.mode == .import {
            controller.preselect(browser: browser)
            controller.present()
            return
        }
        show(mode: .import, firstLaunch: false, browser: browser)
    }

    static func show(mode: Mode, firstLaunch: Bool, browser: String? = nil) {
        if let controller {
            if controller.mode == mode { controller.present(); return }
            controller.closeNow()
        }
        if mode == .full {
            guard let app = NSApp.delegate as? AppDelegate else { return }
            var target = app.frontController.flatMap { eligible($0) ? $0 : nil } ?? app.windows.last(where: eligible)
            if target == nil {
                app.newWindow(nil)
                target = app.windows.last(where: eligible)
            }
            guard let target else { return }
            attach(to: target, firstLaunch: firstLaunch)
            return
        }
        let controller = OnboardingWindowHost(browser: browser)
        self.controller = controller
        controller.load()
    }

    private static func attach(to browser: BrowserWindowController, firstLaunch: Bool) {
        if firstLaunch, let window = browser.window, let screen = window.screen ?? NSScreen.main {
            let area = screen.visibleFrame
            let scale = min(1, area.width * 0.9 / 1200, area.height * 0.9 / 720)
            let width = max(window.minSize.width, (1200 * scale).rounded())
            let height = max(window.minSize.height, (720 * scale).rounded())
            window.setFrame(NSRect(x: (area.midX - width / 2).rounded(), y: (area.midY - height / 2).rounded(),
                                   width: width, height: height), display: false)
        }
        let overlay = OnboardingOverlay(browser: browser, firstLaunch: firstLaunch)
        controller = overlay
        overlay.load()
    }

    static func closed(_ controller: OnboardingHost) {
        if self.controller === controller { self.controller = nil }
    }

    /// True for the welcome's own web view: only it may use `onboarding.*`.
    static func hosts(_ webView: WKWebView?) -> Bool {
        guard let webView, let controller else { return false }
        return controller.webView === webView
    }
}

extension AppDelegate {
    /// App menu ▸ Welcome to Kite…
    @objc func showWelcome(_ sender: Any?) { Onboarding.show() }
}

// MARK: - Host

/// kite://welcome's web view and its session, in the browser window (`OnboardingOverlay`) or
/// in the import window (`OnboardingWindowHost`). The page draws everything (CSS transitions on
/// the compositor).
@MainActor
class OnboardingHost: NSObject, WKNavigationDelegate {
    let mode: Onboarding.Mode
    let firstLaunch: Bool
    private(set) var preselectedBrowser: String?
    let webView: WKWebView
    /// The page said it is ready (first paint done).
    private(set) var isReady = false
    let session = OnboardingSession()

    /// The window the page is in.
    var window: NSWindow? { nil }

    init(mode: Onboarding.Mode, firstLaunch: Bool, browser: String?, size: NSSize) {
        self.mode = mode
        self.firstLaunch = firstLaunch
        self.preselectedBrowser = browser
        let configuration = WKWebViewConfiguration()
        WebEngine.shared.useSharedPool(configuration)   // not a pool of its own (one font listing per pool)
        configuration.websiteDataStore = WebEngine.shared.dataStore(isPrivate: false)
        InternalPages.shared.register(on: configuration)
        webView = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: configuration)
        webView.setValue(false, forKey: "drawsBackground")   // what is behind shows until the page paints
        webView.autoresizingMask = [.width, .height]
        webView.allowsMagnification = false
        super.init()
        webView.navigationDelegate = self
        session.controller = self
    }

    var url: URL {
        var text = "\(InternalPages.scheme)://welcome?mode=\(mode.rawValue)"
        if let preselectedBrowser, preselectedBrowser.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) {
            text += "&browser=" + preselectedBrowser
        }
        return URL(string: text)!
    }

    func load() {
        present()
        webView.load(URLRequest(url: url))
    }

    func pageReady() {
        isReady = true
    }

    func preselect(browser: String?) {
        guard let browser, isReady else { preselectedBrowser = browser; return }
        preselectedBrowser = browser
        send("preselect", ["browser": browser])
    }

    func present() {}

    func finish() { closeNow() }

    func closeNow() {}

    /// A `kite:onboarding` event to the page: `{ type, ...detail }`. `type` is the event's
    /// name: a detail must not use that key (it would be overwritten).
    func send(_ type: String, _ detail: [String: Any] = [:]) {
        var payload = detail
        payload["type"] = type
        guard isReady, let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("dispatchEvent(new CustomEvent('kite:onboarding', { detail: \(json) }))")
    }

    /// Gone (closed, dismissed or finished): the launch flags, the import, the page.
    func didClose() {
        if mode == .full {
            if Onboarding.hasAcceptedTerms {
                Onboarding.markCompleted()
            } else {
                UserDefaults.standard.set(Onboarding.version, forKey: Onboarding.dismissedKey)
            }
        }
        session.cancel()
        webView.navigationDelegate = nil
        Onboarding.closed(self)
    }

    /// Test runs keep windows off-screen, where they count as occluded and WebKit would
    /// stop rendering (frozen transitions, stale snapshots): ignore occlusion there.
    static func ignoreOcclusion(_ webView: WKWebView) {
        let selector = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(webView, selector, false)
    }

    #if DEBUG
    // MARK: Self-test access

    /// The page's `KiteWelcome.state()` (step, rows, buttons…).
    func pageState() async -> [String: Any] {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript("JSON.stringify(window.KiteWelcome ? KiteWelcome.state() : {})") { value, _ in
                let data = (value as? String).map { Data($0.utf8) } ?? Data()
                let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                continuation.resume(returning: object)
            }
        }
    }

    /// Runs page script (clicks, keys) and waits for it.
    func run(_ script: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            webView.evaluateJavaScript(script) { _, _ in continuation.resume() }
        }
    }

    /// A PNG of the page alone, for design review.
    func snapshot(to file: URL) async -> Bool {
        let image: NSImage? = await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: nil) { image, _ in continuation.resume(returning: image) }
        }
        guard let image, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return false }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? png.write(to: file)) != nil
    }
    #endif

    // MARK: Navigation

    /// Only the welcome page loads here; any other link opens in a browser window.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if url.scheme == InternalPages.scheme, url.host == "welcome" { decisionHandler(.allow); return }
        decisionHandler(.cancel)
        if InternalPages.isOpenable(url) { InternalPages.browserWindow()?.open(url, newTab: true) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isReady = false
        webView.reload()
    }
}

// MARK: - Import window

/// Off-screen in background test runs (like the browser windows); ⌘W closes it.
private final class OnboardingWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        AppDelegate.isBackground ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers == "w" { performClose(nil); return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// The import flow in a small window of its own. Present the window before loading so
/// WebKit can paint immediately.
@MainActor
final class OnboardingWindowHost: OnboardingHost, NSWindowDelegate {
    private let panel: OnboardingWindow
    private var closing = false
    private var presented = false

    static let size = NSSize(width: 940, height: 570)

    override var window: NSWindow? { panel }

    init(browser: String?) {
        let size = Self.size
        panel = OnboardingWindow(contentRect: NSRect(origin: .zero, size: size),
                                 styleMask: [.titled, .closable, .fullSizeContentView],
                                 backing: .buffered, defer: true)
        super.init(mode: .import, firstLaunch: false, browser: browser, size: size)
        panel.isReleasedWhenClosed = false
        panel.title = "Import Browser Data"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.tabbingMode = .disallowed
        panel.collectionBehavior = [.fullScreenNone]
        panel.backgroundColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.contentView = webView
        if AppDelegate.isTestBackground { Self.ignoreOcclusion(webView) }
        panel.delegate = self
    }

    override func present() {
        guard !closing else { return }
        if AppDelegate.isBackground {
            // Tests: fully off-screen, behind everything, never key.
            if !presented {
                panel.setFrameOrigin(AgentHeadless.offscreenOrigin)
                AgentHeadless.ignoreOcclusion(webView)
                panel.orderBack(nil)
                // WebKit re-reads the view's visibility only when the view or window changes.
                webView.isHidden = true
                webView.isHidden = false
            }
            presented = true
            return
        }
        if presented {
            panel.makeKeyAndOrderFront(nil)
            NSApp.activateKite()
            return
        }
        presented = true
        // Centered on the browser window (or the main screen).
        let anchor = (NSApp.delegate as? AppDelegate)?.frontController?.window
        if let anchor, anchor.isVisible {
            let frame = anchor.frame
            panel.setFrameOrigin(NSPoint(x: (frame.midX - panel.frame.width / 2).rounded(),
                                         y: (frame.midY - panel.frame.height / 2 + 20).rounded()))
        } else {
            panel.center()
        }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activateKite()
        panel.makeFirstResponder(webView)
    }

    /// Fades out, then closes (Done, Cancel).
    override func finish() {
        guard !closing else { return }
        guard panel.isVisible, !AppDelegate.isBackground, !Motion.reduceMotion else { panel.close(); return }
        closing = true
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [panel] in
            MainActor.assumeIsolated { panel.close() }
        })
    }

    override func closeNow() { panel.close() }

    func windowWillClose(_ notification: Notification) {
        didClose()
        // The browser window takes the keyboard back.
        if !AppDelegate.isBackground, let front = (NSApp.delegate as? AppDelegate)?.frontController?.window, front.isVisible {
            front.makeKeyAndOrderFront(nil)
        }
        // Frees the page's web content process once the window is gone.
        DispatchQueue.main.async { [webView] in webView.removeFromSuperview() }
    }
}
