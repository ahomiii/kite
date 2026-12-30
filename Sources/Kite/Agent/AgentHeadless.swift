import AppKit
import WebKit

/// Headless mode: `Kite --headless` (or `-KiteHeadless YES`, which the stdio bridge
/// passes when it has to start Kite for an agent).
///
/// - No Dock icon or menu bar (accessory activation policy), Kite never activates,
///   and every window opens fully off-screen. WebKit's window-occlusion detection
///   is turned off for those windows' web views, so pages load, run and render as
///   if visible: snapshots, screenshots and input all work.
/// - Nothing from this mode reaches the user's saved session: the session isn't
///   restored, and windows opened while headless are left out of Session.plist.
/// - The user opening Kite (Dock, Finder, `open`, a link from another app, a second
///   launch) turns the process into the normal app: regular activation policy, the
///   user's session restored on screen. The agent's windows stay off-screen and out
///   of the session; `set_window(show: true)` brings one on screen.
/// - While headless, one timer checks every minute (at most) and quits Kite once no
///   agent is connected (no live stdio bridge, no request) for `idleQuitAfter`.
@MainActor
enum AgentHeadless {
    /// Launched headless (decided before AppKit starts).
    nonisolated static let requested = CommandLine.arguments.dropFirst().contains("--headless")
        || LaunchArguments.bool("KiteHeadless")

    /// Headless and not (yet) opened by the user.
    private(set) static var isHidden = requested
    /// Started headless, then the user opened Kite.
    private(set) static var didTransition = false

    /// `-KiteHeadlessIdleQuit <seconds>` (launch argument), default 5 minutes.
    static let idleQuitAfter: TimeInterval = {
        let value = LaunchArguments.double("KiteHeadlessIdleQuit")
        return value > 0 ? value : 300
    }()

    private static let hiddenWindows = NSHashTable<NSWindow>.weakObjects()
    private static var agentModels: [WeakBox<BrowserModel>] = []
    private static var timer: Timer?
    private static var lastActivity = Date()

    // MARK: Windows

    /// Windows opened while headless: off-screen, out of the Window menu and the session.
    static func place(_ controller: BrowserWindowController) {
        guard let window = controller.window else { return }
        hiddenWindows.add(window)
        agentModels.removeAll { $0.value == nil }
        agentModels.append(WeakBox(controller.model))
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior.insert([.ignoresCycle, .transient])
        window.collectionBehavior.remove(.fullScreenPrimary)
        window.setFrameOrigin(offscreenOrigin)
        window.orderBack(nil)
        controller.windowDidOrderIn()
        prepare(controller.model.selectedTab?.webView)
        controller.model.observe { [weak model = controller.model] event in
            guard case .selection = event else { return }
            prepare(model?.selectedTab?.webView)
        }
    }

    /// Off-screen agent windows act as the key window for their pages, like a headless
    /// browser's: `document.hasFocus()`, focus/blur events, the caret and CSS `:hover`
    /// behave as for a user, though Kite never activates. AppKit's key window (where
    /// the user's keystrokes go) is unaffected.
    static func actsAsKey(_ window: NSWindow) -> Bool { hiddenWindows.contains(window) || Bench.actsAsKey }

    static func isHiddenWindow(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return hiddenWindows.contains(window)
    }

    /// Windows of agents' headless work: never saved in the user's session.
    static func isAgentModel(_ model: BrowserModel) -> Bool {
        agentModels.contains { $0.value === model }
    }

    /// Brings an agent's off-screen window on screen (normal mode only). It then
    /// counts as a normal window, saved with the session.
    static func show(_ controller: BrowserWindowController) -> Bool {
        guard !isHidden, let window = controller.window, isHiddenWindow(window) else { return false }
        hiddenWindows.remove(window)
        WebFeatureFlags.setOffscreen(false, for: controller.model.selectedTab?.webView)
        agentModels.removeAll { $0.value == nil || $0.value === controller.model }
        window.isExcludedFromWindowsMenu = false
        window.collectionBehavior.remove([.ignoresCycle, .transient])
        if AppDelegate.isTestBackground { return true }
        window.center()
        if NSApp.isActive { window.makeKeyAndOrderFront(nil) } else { window.orderFront(nil) }
        SessionStore.shared.setNeedsSave()
        return true
    }

    /// An agent asked the user for help (AgentHelp) and they want to see the page: its window comes on screen, also
    /// while headless, and stays the agent's (out of the session). `takeBack` puts it away again.
    static func lend(_ controller: BrowserWindowController) {
        guard let window = controller.window, isHiddenWindow(window) else { return }
        hiddenWindows.remove(window)
        WebFeatureFlags.setOffscreen(false, for: controller.model.selectedTab?.webView)
        if !AppDelegate.isTestBackground { window.center() }
    }

    static func takeBack(_ controller: BrowserWindowController) {
        guard let window = controller.window, !isHiddenWindow(window), isAgentModel(controller.model) else { return }
        hiddenWindows.add(window)
        window.setFrameOrigin(offscreenOrigin)
        window.orderBack(nil)
        WebFeatureFlags.setOffscreen(true, for: controller.model.selectedTab?.webView)
        if isHidden, NSApp.isActive { NSApp.deactivate() }
    }

    /// Where hidden windows go: well past the right edge of every display, so no
    /// part of them (or their shadow) is ever on screen. Never a sliver: the user
    /// would see its edge.
    static var offscreenOrigin: NSPoint {
        let screens = NSScreen.screens.map(\.frame).reduce(NSRect.zero) { $0.union($1) }
        // `-KiteCapturable YES` (test mode only, for `screencapture -l` design shots,
        // which can't grab Kite's windows fully off-screen): a 1 pt sliver instead.
        return NSPoint(x: capturable ? screens.maxX - 1 : screens.maxX + offscreenDistance, y: screens.minY)
    }

    /// Many display widths, not just past the edge: while the user switches Spaces, macOS
    /// slides every window of a Space sideways by a display's width, and one parked 400 pt
    /// out came through the picture (2026-12-16).
    static let offscreenDistance: CGFloat = 16_000

    static let capturable = AppDelegate.isTestBackground && LaunchArguments.bool("KiteCapturable")

    /// Test mode (-KiteBackground): every web view ignores window occlusion, since
    /// test windows are fully off-screen (WebKit would otherwise stop rendering).
    static func ignoreOcclusion(_ webView: WKWebView) {
        guard let imp = occlusionSPI else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(imp, to: Setter.self)(webView, occlusionSelector, false)
    }

    private static let occlusionSelector = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
    private static let occlusionSPI: IMP? = class_getInstanceMethod(WKWebView.self, occlusionSelector).map(method_getImplementation)

    /// Off-screen windows count as occluded: WebKit would stop rendering and
    /// throttle the page. Their web views ignore occlusion instead.
    static func prepare(_ webView: WKWebView?) {
        guard let webView, isHiddenWindow(webView.window) else { return }
        WebFeatureFlags.setOffscreen(true, for: webView)   // nobody sees it: no 120 Hz rendering
        guard let imp = occlusionSPI, !prepared.contains(webView) else { return }
        prepared.add(webView)
        rested.remove(webView)
        AgentHooks.noteUse(webView)   // also a page that just opened, before any call on it
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(imp, to: Setter.self)(webView, occlusionSelector, false)
        if mediaSuspended.contains(webView) {
            mediaSuspended.remove(webView)
            webView.setAllMediaPlaybackSuspended(false)
        }
        // WebKit re-reads the view's visibility only when the view or window changes: nudge it.
        webView.isHidden = true
        webView.isHidden = false
        // …and the window's key state (actsAsKey), with the page as first responder, so
        // the page has focus like the front page of a focused window.
        if let window = webView.window {
            if !(window.firstResponder is NSText) { window.makeFirstResponder(webView) }
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        }
    }

    private static let prepared = NSHashTable<WKWebView>.weakObjects()

    /// Pages whose media playback `rest` suspended.
    private static let mediaSuspended = NSHashTable<WKWebView>.weakObjects()
    /// Pages `rest` put to rest, each woken by the next agent call on it (`wake`).
    private static let rested = NSHashTable<WKWebView>.weakObjects()

    /// No agent used a page for `AgentHub.idleTimeout` (or all sessions ended: `unused` is
    /// nil): off-screen, it stops acting as visible, so WebKit treats
    /// them like a page in a covered window (no rendering, no animation frames,
    /// throttled timers) instead of drawing them at full rate for nobody, and their
    /// media is suspended unless it plays sound (a muted autoplay video would otherwise
    /// keep the GPU process decoding). The agent's next call on a page prepares it
    /// again (`prepare`): visible, media resumed where it was.
    static func rest(where unused: ((WKWebView) -> Bool)? = nil) {
        guard let imp = occlusionSPI else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        for webView in prepared.allObjects where isHiddenWindow(webView.window) && unused?(webView) ?? true {
            prepared.remove(webView)
            rested.add(webView)
            unsafeBitCast(imp, to: Setter.self)(webView, occlusionSelector, true)
            webView.isHidden = true
            webView.isHidden = false
            if !WebKitPrivate.isPlayingAudio(webView) {
                mediaSuspended.add(webView)
                webView.setAllMediaPlaybackSuspended(true)
            }
        }
    }

    /// Before an agent's call on a rested page: it is visible again, and WebKit has told it so
    /// (`visibilityState`, rendering, timers) before the call reads or drives it. The other
    /// rested pages stay at rest.
    static func wake(_ webView: WKWebView?) async {
        guard let webView, rested.contains(webView) else { return }
        rested.remove(webView)
        prepare(webView)
        let selector = NSSelectorFromString("_doAfterActivityStateUpdate:")
        if webView.responds(to: selector) {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                var finished = false
                let finish = { if !finished { finished = true; done.resume() } }
                let block: @convention(block) () -> Void = { MainActor.assumeIsolated { finish() } }
                webView.perform(selector, with: unsafeBitCast(block, to: AnyObject.self))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MainActor.assumeIsolated { finish() } }
            }
        }
    }

    // MARK: Becoming the normal app

    /// The user opened Kite while it ran headless: become the normal app. Returns
    /// true if this call did the switch (the caller then activates the app).
    @discardableResult
    static func userOpened(_ app: AppDelegate) -> Bool {
        guard isHidden else { return false }
        isHidden = false
        didTransition = true
        timer?.invalidate()
        timer = nil
        if !AppDelegate.isTestBackground { NSApp.setActivationPolicy(.regular) }
        if lifecycleDeferred {
            lifecycleDeferred = false
            pressure?.cancel()
            pressure = nil
            TabLifecycle.shared.start()
        }
        app.restoreUserSession()
        AgentHub.shared.headlessEnded()
        return true
    }

    private static var lifecycleDeferred = false
    private static var pressure: DispatchSourceMemoryPressure?

    /// TabLifecycle's sweep timer waits for the normal app; memory pressure (an
    /// event source, no wakeups) still puts background tabs to sleep.
    static func deferTabLifecycle() {
        guard isHidden, !lifecycleDeferred else { return }
        lifecycleDeferred = true
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated { TabLifecycle.shared.handleMemoryPressure(critical: source.data.contains(.critical)) }
        }
        source.resume()
        pressure = source
    }

    // MARK: Idle quit

    static func didFinishLaunching() {
        guard isHidden, timer == nil else { return }
        lastActivity = Date()
        let interval = min(60, max(1, idleQuitAfter / 2))
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated { AgentHeadless.tick() }
        }
        timer.tolerance = interval / 2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Every agent request.
    static func noteActivity() { if isHidden { lastActivity = Date() } }

    private static func tick() {
        guard isHidden else { timer?.invalidate(); timer = nil; return }
        AgentHub.shared.restIfQuiet()
        if AgentHub.shared.keepsHeadlessAlive || DownloadManager.shared.activeCount > 0 { lastActivity = Date(); return }
        guard Date().timeIntervalSince(lastActivity) >= idleQuitAfter else { return }
        FileHandle.standardError.write(Data("Kite: headless and no agent connected for \(Int(idleQuitAfter)) s, quitting\n".utf8))
        NSApp.terminate(nil)
    }

    /// For list_windows.
    static var mode: String { isHidden ? "headless" : (didTransition ? "normal (started headless)" : "normal") }
}
