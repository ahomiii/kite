import UIKit
import WebKit

/// Never a blank page while the next one hasn't painted (the Mac app's rule, docs/performance.md
/// "No blank page between pages"). A web view that has painted nothing yet (a typed address in
/// a new tab, a restored or slept tab shown again, the tab at launch) goes in *under* what was
/// there, which stays until WebKit's first visually non-empty layout (`WebHooks.firstPaint`):
///
/// - typed in a new tab: the start page stays (at most 4 s), as in Safari;
/// - a tab without a web view shown again (also the restored tab at launch): its tab-overview
///   snapshot (at most 3 s), else the page background (`Design.pageBackground`: no white
///   flash in dark mode).
///
/// Between pages of one tab WebKit already keeps the old page until the new one paints.
@MainActor
enum PageCover {
    /// Web views that have painted something.
    private static let painted = NSHashTable<KiteWebView>.weakObjects()

    private final class State {
        weak var tab: Tab?
        var snapshotView: UIImageView?
        var timeout: DispatchWorkItem?
    }

    private static var states: [ObjectIdentifier: State] = [:]

    static func install() {
        WebHooks.shared.firstPaint.append { tab in
            if let webView = tab.webView { painted.add(webView) }
            guard let store = tab.store, let browser = BrowserViewController.forStore(store) else { return }
            uncover(browser, tab: tab)
        }
        // A page that loaded without a visually non-empty layout (an empty document): show it.
        WebHooks.shared.didFinish.append { tab in
            guard let store = tab.store, let browser = BrowserViewController.forStore(store) else { return }
            uncover(browser, tab: tab)
        }
    }

    static func hasPainted(_ webView: KiteWebView) -> Bool { painted.contains(webView) }

    /// `showPageOrStart` put `webView` (the selected tab's) on screen: show the page, or keep a
    /// cover over it until it paints.
    static func update(_ browser: BrowserViewController, tab: Tab, webView: KiteWebView) {
        clear(browser)
        if tab.isBlank || hasPainted(webView) || Bench.off("Cover") {
            browser.showStartPage(tab.isBlank)
            return
        }
        let state = State()
        state.tab = tab
        states[ObjectIdentifier(browser)] = state
        let seconds: Double
        if let page = browser.startPage {
            seconds = 4   // typed in a new tab: the start page stays
            browser.pageContainer.bringSubviewToFront(page.view)
        } else {
            seconds = 3
            showSnapshot(browser, tab: tab, state: state)
        }
        let timeout = DispatchWorkItem { [weak browser, weak tab] in
            MainActor.assumeIsolated {
                guard let browser, let tab else { return }
                uncover(browser, tab: tab)
            }
        }
        state.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: timeout)
    }

    private static func showSnapshot(_ browser: BrowserViewController, tab: Tab, state: State) {
        guard let image = tab.snapshot else { return }
        let view = UIImageView(image: image)
        view.frame = browser.pageContainer.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        view.backgroundColor = Design.pageBackground
        view.isAccessibilityElement = false
        browser.pageContainer.addSubview(view)
        state.snapshotView = view
    }

    static func uncover(_ browser: BrowserViewController, tab: Tab) {
        guard let state = states[ObjectIdentifier(browser)], state.tab === tab else { return }
        clear(browser)
        if browser.store.selected === tab, tab.hasWebView { browser.showStartPage(tab.isBlank) }
    }

    static func clear(_ browser: BrowserViewController) {
        guard let state = states.removeValue(forKey: ObjectIdentifier(browser)) else { return }
        state.timeout?.cancel()
        state.snapshotView?.removeFromSuperview()
    }
}
