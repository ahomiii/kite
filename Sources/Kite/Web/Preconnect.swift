import AppKit
import WebKit

/// Warms the connection (DNS, TCP, TLS) for a navigation the user is about to make:
/// the address bar's search engine and top history hit while typing, and a link to
/// another site after the pointer rests on it. Each origin at most once per 30 s.
///
/// The network process preconnects in the page's own session (`-[WKWebView
/// _preconnectToServer:]`, WebKit SPI, checked at runtime): the selected tab's web
/// view, or on a new tab page the spare web view (WebEngine). Without either, nothing
/// is sent. Measured on 18 real sites: time to first byte 99 → 55 ms (median); a
/// DNS-only lookup from the app process showed no reliable gain and is not done.
///
/// Balanced mode makes no guesses: only `predictive: false` hints (a load that is starting
/// now) go out there.
@MainActor
enum Preconnect {
    private static var recent: [String: Date] = [:]
    private static let interval: TimeInterval = 30
    private static let selector = NSSelectorFromString("_preconnectToServer:")
    /// Hover intent: the pointer must rest on a link this long.
    private static var pendingHover: DispatchWorkItem?
    private static var hoveredLink: URL?
    /// The page that link is in: the same address in another tab, or in the page Back brought back, is another hover.
    private static weak var hoveredPage: WKWebView?

    /// Preconnects to `url`'s origin in `webView`'s session. `predictive`: a guess at what the
    /// user will open (not in Balanced), not a load that starts now.
    static func hint(_ url: URL?, webView: WKWebView?, predictive: Bool = true) {
        guard !predictive || Predict.mode.warmsConnections, let url, let webView, webView.responds(to: selector), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host?.lowercased(), !host.isEmpty,
              let origin = URL(string: "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")) else { return }
        let now = Date()
        let key = origin.absoluteString
        if let last = recent[key], now.timeIntervalSince(last) < interval { return }
        if recent.count > 256 { recent = recent.filter { now.timeIntervalSince($0.value) < interval } }
        recent[key] = now
        webView.perform(selector, with: origin)
        count += 1
    }

    /// The address bar of `model`'s window will probably load `url`.
    static func hint(_ url: URL?, in model: BrowserModel?) {
        guard let model else { return }
        hint(url, webView: model.selectedTab?.webView ?? WebEngine.shared.spareWebViewForHints(isPrivate: model.isPrivate))
    }

    /// The pointer is over a link (nil: over none) in `webView`'s page, the page of `tab`. Once it
    /// rests there (`hoverDelay`), Performance mode loads the link's page hidden
    /// (`Preloader.hoverLink`); otherwise a link to another site gets its connection opened.
    /// `preloads`: the link may load as a page (main frame, no download).
    static func hover(_ link: URL?, preloads: Bool = true, in webView: WKWebView, of tab: Tab) {
        guard link != hoveredLink || link != nil && webView !== hoveredPage else { return }   // still over the same link
        hoveredLink = link
        hoveredPage = webView
        pendingHover?.cancel()
        pendingHover = nil
        // Left the link: the page loaded for it starts its grace period now.
        if link == nil || Preloader.instance != nil { Preloader.instance?.hoverLink(nil, in: webView, of: tab) }
        guard let link else { return }
        let work = DispatchWorkItem { [weak webView, weak tab] in
            MainActor.assumeIsolated {
                guard let webView, let tab, webView.window != nil, hoveredLink == link else { return }
                if preloads, Predict.mode.preloads, Preloader.shared.hoverLink(link, in: webView, of: tab) { return }
                // Same site as the page: its connection is already open.
                guard link.host?.lowercased() != webView.url?.host?.lowercased() else { return }
                hint(link, webView: webView)
            }
        }
        pendingHover = work
        if hoverDelay <= 0 {
            DispatchQueue.main.async(execute: work)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + hoverDelay, execute: work)
        }
    }

    /// `webView` shows a new document: nothing reports leaving the link that was clicked, so the pointer is on none now.
    static func documentChanged(in webView: WKWebView?) {
        guard let webView, webView === hoveredPage else { return }
        hoveredLink = nil
        hoveredPage = nil
        pendingHover?.cancel()
        pendingHover = nil
    }

    /// Hover intent: how long the pointer rests on a link before anything happens. 50 ms
    /// since Dec 15 (the owner's rule). Without it (Dec 11 to 15) half of the unused hover loads
    /// were links the pointer only crossed, gone within 86 ms.
    static let hoverDelay: TimeInterval = 0.05
    /// How long the pointer rests on a sleeping tab before it wakes.
    static let tabRestDelay: TimeInterval = 0.05

    /// The tab the pointer is over now (the Preloader keeps it awake).
    static var hoveredTabNow: Tab? { hoveredTab }

    private static var pendingTabHover: DispatchWorkItem?
    private static weak var hoveredTab: Tab?
    /// A live hidden tab whose suspended WebContent process was warmed on hover so clicking it paints at once.
    private static weak var warmedLiveTab: Tab?

    private static func restWarmedLiveTab() {
        guard let previous = warmedLiveTab else { return }
        warmedLiveTab = nil
        guard let webView = previous.webView, !AgentHooks.isControlled(webView) else { return }
        if webView.configuration.preferences.hiddenPagePolicy == .none {
            webView.configuration.preferences.hiddenPagePolicy = .suspend
        }
    }

    /// The pointer is over a tab in the strip or sidebar (nil: over none). A tab without a
    /// web view (restored at launch, or asleep) reloads its page when selected: once the
    /// pointer rests on it, start what that needs: a web content process (the spare web view,
    /// which the tab then takes) and the connection to its site. A live hidden tab wakes its
    /// suspended WebContent process on hover while keeping `document.hidden` true, and suspends
    /// again as soon as the pointer moves off it. Never in private windows.
    ///
    /// A pane of a split view (its pill in the Vertical sidebar's split row): a click shows every
    /// pane, so every sleeping pane gets the same, whichever pill the pointer is on.
    static func hoverTab(_ tab: Tab?, in model: BrowserModel?) {
        guard tab !== hoveredTab else { return }
        PointerPredictor.tabHoverChanged(from: hoveredTab, to: tab)
        if warmedLiveTab !== tab { restWarmedLiveTab() }
        hoveredTab = tab
        pendingTabHover?.cancel()
        pendingTabHover = nil
        guard let tab, let model, !Bench.off("TabHover"), tab !== model.selectedTab else { return }
        let partners = model.splitPartners(of: tab)
        // A pane of the split on screen: every pane is awake already.
        guard !partners.contains(where: { $0 === model.selectedTab }) else { return }
        if tab.isLive {
            if let webView = tab.webView, webView.window == nil,
               webView.configuration.preferences.hiddenPagePolicy == .suspend {
                webView.configuration.preferences.hiddenPagePolicy = .none
                warmedLiveTab = tab
            }
            guard partners.contains(where: { !$0.isLive }) else { return }
        }
        guard !tab.isPrivate, !model.isPrivate, Self.sleepingPane(of: tab, partners) != nil else { return }
        let work = DispatchWorkItem { [weak tab, weak model] in
            MainActor.assumeIsolated {
                guard let tab, let model, tab === hoveredTab else { return }
                let partners = model.splitPartners(of: tab)
                // The pane that wakes first; the Preloader wakes the split's other panes with it.
                guard let lead = Self.sleepingPane(of: tab, partners) else { return }
                if PointerPredictor.wakeRestingTab(lead, in: model) { return }   // Performance: wake it
                guard Predict.mode.warmsConnections else { return }   // Balanced: nothing ahead of time
                WebEngine.shared.prepareSpareWebView(for: model)
                for pane in [tab] + partners where !pane.isLive { hint(pane.url, in: model) }
            }
        }
        pendingTabHover = work
        if tabRestDelay <= 0 {
            DispatchQueue.main.async(execute: work)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + tabRestDelay, execute: work)
        }
    }

    /// The hovered tab if it sleeps, else the first sleeping pane of its split: one whose page
    /// may load ahead of time (http or https).
    private static func sleepingPane(of tab: Tab, _ partners: [Tab]) -> Tab? {
        ([tab] + partners).first { pane in
            guard !pane.isLive, let scheme = pane.url?.scheme?.lowercased() else { return false }
            return scheme == "https" || scheme == "http"
        }
    }

    /// The pointer left `tab` (rows report leaving and entering in either order).
    static func endTabHover(_ tab: Tab) {
        if tab === hoveredTab { hoverTab(nil, in: nil) }
        else if tab === warmedLiveTab { restWarmedLiveTab() }
    }

    /// A tab left the screen: if hover had temporarily unsuspended it, restore `.suspend`.
    static func tabLeftScreen(_ tab: Tab) {
        if tab === warmedLiveTab { restWarmedLiveTab() }
    }

    /// Preconnects sent (self-tests).
    private(set) static var count = 0

    #if DEBUG
    static func resetForTesting() { recent.removeAll(); count = 0 }
    #endif
}

#if DEBUG || KITE_BENCH
/// Bench (BenchScenario's perceived scenario, found by name): the pointer rests on a tab.
@objc(KiteBenchHooks)
final class KiteBenchHooks: NSObject {
    @MainActor @objc static func hoverTab(_ tab: Tab?) { Preconnect.hoverTab(tab, in: tab?.owner) }
}
#endif
