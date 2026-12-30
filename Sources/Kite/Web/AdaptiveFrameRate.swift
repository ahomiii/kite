import AppKit
import WebKit

/// Pages render at the display's rate (120 Hz on ProMotion) only while the user interacts with
/// their window, and near 60 fps otherwise (WebKit's and Safari's default), through WebKit's
/// `PreferPageRenderingUpdatesNear60FPSEnabled` (WebFeatureFlags), flipped on the live page.
///
/// Why: at 120 Hz, a page animating by script (ads, carousels, canvas, a benchmark) costs about
/// +70 % web content CPU and +65 % UI main-thread CPU (docs/performance.md), and WebKit's idle
/// window after each frame, where it runs opportunistic garbage collection, is halved (8.3 ms
/// instead of 16.7). What 120 Hz buys is smooth script-driven motion under the user's hand:
/// smooth-scroll libraries, scroll-linked headers, drag and pinch effects.
///
/// - Up at once: the first scroll-wheel event (a trackpad touch sends one, `mayBegin`, before
///   anything moves), gesture, click, drag or key press in a window switches every page shown
///   in it. WebKit's own scrolling and accelerated CSS animations run at the display's rate
///   either way; this only decides how often the page itself renders (rAF, layout, commits).
/// - Down after `calmSeconds` without input (momentum scrolling sends events until it stops, so
///   it counts as input), so smooth-scroll libraries finishing their glide stay at 120.
/// - A page coming on screen in a window that is being used (a tab switch by key) starts at the
///   window's rate. Pages nobody sees (agents' off-screen windows) stay near 60 fps.
/// - Mouse moves count only while a page is in element fullscreen (games, pointer lock).
/// - Two preference changes per burst of input at most (up, then down), whatever the event rate:
///   each change sends the page's preference store to its web content process.
///
/// Video is unaffected (its frames don't go through the page's rendering updates). A page that
/// animates by script with nobody touching it renders at 60, as in Safari.
///
/// `-KiteAdaptiveFrameRate NO`: always the display's rate, as before.
/// `-KiteWebFeatures PreferPageRenderingUpdatesNear60FPSEnabled=0|1` (debug, bench): fixed 120 / 60.
@MainActor
enum AdaptiveFrameRate {
    /// Quiet time before pages go back to 60 fps.
    static let calmSeconds: TimeInterval = 1.5

    /// Adaptive unless turned off at launch.
    nonisolated static let launchEnabled = LaunchArguments.string("KiteAdaptiveFrameRate").map { !["no", "false", "0"].contains($0.lowercased()) } ?? true

    /// Adaptive in this run (not turned off, not fixed by `-KiteWebFeatures`).
    static let isAdaptive = launchEnabled && WebFeatureFlags.overrides[WebFeatureFlags.near60] == nil

    /// The 60 fps preference of a page at rest (true when adaptive).
    static var restValue: Bool { WebFeatureFlags.flags[WebFeatureFlags.near60] ?? true }

    /// Web views in a window (KiteWebView reports itself).
    private static let attached = NSHashTable<WKWebView>.weakObjects()
    /// Pages rendering at the display's rate because of input.
    private static let boosted = NSHashTable<WKWebView>.weakObjects()
    /// Pages nobody sees: near 60 fps whatever happens.
    private static let offscreen = NSHashTable<WKWebView>.weakObjects()
    /// The window of the last input, and when (seconds since boot, the clock of `NSEvent.timestamp`).
    private static weak var inputWindow: NSWindow?
    private static var lastInput: TimeInterval = -.infinity
    private static var calmTimer: Timer?
    private static var monitor: Any?

    #if DEBUG
    /// Self-tests: preference changes made for input so far (up and down).
    private(set) static var switches = 0
    #endif

    private static let events: NSEvent.EventTypeMask = [
        .scrollWheel, .swipe, .magnify, .rotate, .smartMagnify, .beginGesture, .endGesture,
        .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .otherMouseDown, .otherMouseDragged,
        .keyDown, .mouseMoved,
    ]

    private static func installIfNeeded() {
        guard monitor == nil, isAdaptive else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: events) { event in
            MainActor.assumeIsolated { input(event) }
            return event
        }
    }

    /// Every event the monitor sees: cheap unless it starts a burst of input.
    static func input(_ event: NSEvent) {
        if event.type == .mouseMoved, !PageFullscreen.shared.isActive { return }
        guard let window = event.window else { return }
        noteInput(in: window)
    }

    /// The user acted in `window` (also: synthetic input of probes and self-tests, which skips
    /// the event monitor).
    static func noteInput(in window: NSWindow) {
        let now = ProcessInfo.processInfo.systemUptime
        if window === inputWindow, now - lastInput < calmSeconds {
            lastInput = now   // the burst goes on: nothing to change
            return
        }
        // A 60 Hz display (an external monitor) gains nothing: no preference change at all.
        guard (window.screen?.maximumFramesPerSecond ?? 60) > 60 || forceHighRefreshForTesting,
              !AgentHeadless.isHiddenWindow(window) else { return }
        inputWindow = window
        lastInput = now
        for webView in attached.allObjects where webView.window === window { boost(webView) }
        scheduleCalm(after: calmSeconds)
    }

    /// KiteWebView moved into or out of a window.
    static func didMoveToWindow(_ webView: WKWebView) {
        guard isAdaptive else { return }
        installIfNeeded()
        guard let window = webView.window else { attached.remove(webView); return }
        attached.add(webView)
        if window === inputWindow, ProcessInfo.processInfo.systemUptime - lastInput < calmSeconds { boost(webView) }
    }

    /// WebFeatureFlags.setOffscreen.
    static func setOffscreen(_ isOffscreen: Bool, _ webView: WKWebView) {
        if isOffscreen {
            offscreen.add(webView)
            boosted.remove(webView)
            WebFeatureFlags.setRendersNear60(true, for: webView)
        } else {
            offscreen.remove(webView)
            WebFeatureFlags.setRendersNear60(restValue, for: webView)
            if isAdaptive, let window = webView.window, window === inputWindow,
               ProcessInfo.processInfo.systemUptime - lastInput < calmSeconds { boost(webView) }
        }
    }

    /// Kept near 60 fps whatever the input (an agent's off-screen page).
    static func isOffscreen(_ webView: WKWebView?) -> Bool { webView.map(offscreen.contains) ?? false }

    private static func boost(_ webView: WKWebView) {
        guard isAdaptive, !offscreen.contains(webView), !boosted.contains(webView) else { return }
        boosted.add(webView)
        if WebFeatureFlags.setRendersNear60(false, for: webView) { countSwitch() }
    }

    private static func scheduleCalm(after seconds: TimeInterval) {
        guard calmTimer == nil else { return }
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated {
                calmTimer = nil
                let quiet = ProcessInfo.processInfo.systemUptime - lastInput
                if quiet < calmSeconds { scheduleCalm(after: calmSeconds - quiet) } else { calm() }
            }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        calmTimer = timer
    }

    /// No input for `calmSeconds`: every boosted page back to 60 fps.
    private static func calm() {
        let pages = boosted.allObjects
        boosted.removeAllObjects()
        inputWindow = nil
        for webView in pages where WebFeatureFlags.setRendersNear60(restValue, for: webView) { countSwitch() }
    }

    private static func countSwitch() {
        #if DEBUG
        switches += 1
        #endif
    }

    /// Self-tests: test windows are off-screen, where `NSWindow.screen` is nil.
    static var forceHighRefreshForTesting = false

    #if DEBUG
    /// Self-tests: whether the page is at the display's rate because of input.
    static func isBoosted(_ webView: WKWebView?) -> Bool { webView.map(boosted.contains) ?? false }
    #endif
}
