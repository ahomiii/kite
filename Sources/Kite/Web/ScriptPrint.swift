import AppKit
import WebKit

/// `window.print()` of one tab: the same print panel as ⌘P, for the frame that asked.
///
/// - The page's script waits while the panel is open (as in Safari and Chrome), so what it
///   does after `print()` happens after printing. WebKit itself sends beforeprint and afterprint.
/// - A tab in the background keeps one request and gets its panel when it comes to the front.
///   Its script goes on at once: a waiting page could not even draw itself for the user.
/// - Nothing shows for windows nobody sees (tests, headless, agents' own).
/// - A page can't hold the user in a loop of panels: after one closes, the next needs a click
///   on the page or a pause that doubles with each panel (Chrome's throttle, 2 to 32 seconds).
@MainActor
final class ScriptPrint {
    private var waiting: (webView: WeakBox<WKWebView>, frame: AnyObject)?
    private var isShowing = false
    /// Panels since the user last clicked on the page, and when the last one closed (seconds since startup).
    private var panels = 0
    private var closedAt: TimeInterval = 0
    private var windowObservers: [NSObjectProtocol] = []

    deinit { windowObservers.forEach(NotificationCenter.default.removeObserver) }

    func requested(_ frame: AnyObject, of webView: WKWebView, mayShow: Bool, reply: @escaping @MainActor () -> Void) {
        guard mayShow, !isShowing, waiting?.webView.value !== webView, !isTooSoon(webView),
              !UserWindow.isNeverSeen(webView.window) else {
            // Not at once: a page calling print() in a loop would keep the main thread busy.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { MainActor.assumeIsolated { reply() } }
            return
        }
        if let window = Self.windowInFront(of: webView) {
            show(frame, of: webView, in: window, then: reply)
        } else {
            waiting = (WeakBox(webView), frame)
            watch(webView.window)
            reply()
        }
    }

    /// The document that asked is gone.
    func pageChanged() {
        waiting = nil
        watch(nil)
    }

    /// The tab may be in front now. (Next turn: the window is still being put together.)
    func showSoon() {
        guard waiting != nil else { return }
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.showWaiting() } }
    }

    private func showWaiting() {
        guard let waiting else { return }
        guard let webView = waiting.webView.value else { pageChanged(); return }
        guard let window = Self.windowInFront(of: webView) else { watch(webView.window); return }
        pageChanged()
        show(waiting.frame, of: webView, in: window, then: {})
    }

    private func show(_ frame: AnyObject, of webView: WKWebView, in window: NSWindow, then: @escaping @MainActor () -> Void) {
        isShowing = true
        panels += 1
        SavePage.printWithPanel(webView, frame: frame, in: window) { [weak self] in
            self?.isShowing = false
            self?.closedAt = ProcessInfo.processInfo.systemUptime
            then()
        }
    }

    private func isTooSoon(_ webView: WKWebView) -> Bool {
        guard panels > 0 else { return false }
        if let page = webView as? KiteWebView, page.lastPress > closedAt { panels = 0; return false }
        return ProcessInfo.processInfo.systemUptime - closedAt < Self.pause(after: panels)
    }

    /// Seconds without a click before a page may ask again.
    static func pause(after panels: Int) -> TimeInterval { min(32, pow(2, TimeInterval(min(panels, 5)))) }

    /// The window showing the page now, when a panel can open on it.
    private static func windowInFront(of webView: WKWebView) -> NSWindow? {
        guard let window = webView.window, !webView.isHiddenOrHasHiddenAncestor,
              UserWindow.canAsk(in: window), window.attachedSheet == nil else { return nil }
        return window
    }

    /// A page on show in a window that can't take the panel yet: in the Dock, or with another sheet open.
    private func watch(_ window: NSWindow?) {
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = window.map { window in
            [NSWindow.didEndSheetNotification, NSWindow.didDeminiaturizeNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.showSoon() }
                }
            }
        } ?? []
    }
}
