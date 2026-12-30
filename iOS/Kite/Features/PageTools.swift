import UIKit
import WebKit

// Safari's page-format menu tools: page zoom (− 100% +, per site), Find on Page,
// Request Desktop / Mobile Website (per site).

// MARK: Find on Page

@MainActor
enum FindOnPage {
    static func install() {
        Panels.findInPage = { browser in present(in: browser) }
        // ⌘F / ⌘G on a hardware keyboard go to the web view's find interaction, so it is
        // on for every page (a small object; the navigator is made only when shown).
        WebHooks.shared.didCommit.append { tab in
            if let webView = tab.webView, !webView.isFindInteractionEnabled { webView.isFindInteractionEnabled = true }
        }
        PageMenu.register(order: 20) { tab, browser in
            guard !tab.isBlank, tab.hasWebView else { return [] }
            let find = UIAction(title: "Find on Page", image: UIImage(systemName: "doc.text.magnifyingglass")) { [weak browser] _ in
                if let browser { present(in: browser) }
            }
            find.accessibilityIdentifier = "menu.find"
            return [find]
        }
    }

    /// WebKit's find navigator (UIFindInteraction, iOS 16+): the bar above the keyboard
    /// with previous / next and the match count, ⌘F / ⌘G on a hardware keyboard.
    static func present(in browser: BrowserViewController, query: String? = nil) {
        guard let webView = browser.selectedWebView else { return }
        if !webView.isFindInteractionEnabled { webView.isFindInteractionEnabled = true }
        guard let interaction = webView.findInteraction else { return }
        if let query { interaction.searchText = query }
        interaction.presentFindNavigator(showingReplace: false)
    }
}

// MARK: Page zoom

/// Safari's aA − 100% +: `WKWebView.pageZoom` (the page reflows, unlike pinch zoom),
/// remembered per site and applied when a page of the site commits.
@MainActor
enum PageZoom {
    static let steps: [Double] = [0.5, 0.75, 0.85, 1, 1.15, 1.25, 1.5, 1.75, 2, 2.5, 3]
    static let values = SiteValues<Double>("kite.siteZoom")

    static func install() {
        WebHooks.shared.didCommit.append { tab in apply(to: tab) }
        PageMenu.register(order: 0) { tab, browser in menu(for: tab, browser: browser) }
    }

    static func zoom(for tab: Tab) -> Double {
        guard let site = SiteKey.host(tab.url) else { return 1 }
        return values.value(for: site, isPrivate: tab.isPrivate) ?? 1
    }

    static func apply(to tab: Tab) {
        guard let webView = tab.webView else { return }
        let zoom = Reader.isActive(tab) ? 1 : zoom(for: tab)
        if abs(webView.pageZoom - zoom) > 0.001 { webView.pageZoom = zoom }
    }

    static func step(_ current: Double, _ direction: Int) -> Double {
        if direction == 0 { return 1 }
        if direction > 0 { return steps.first { $0 > current + 0.001 } ?? steps.last! }
        return steps.last { $0 < current - 0.001 } ?? steps.first!
    }

    static func set(_ zoom: Double, for tab: Tab) {
        guard let site = SiteKey.host(tab.url) else { return }
        values.set(abs(zoom - 1) < 0.001 ? nil : zoom, for: site, isPrivate: tab.isPrivate)
        apply(to: tab)
        // Every tab of the site follows, like Safari.
        for store in TabLifecycle.shared.allStores {
            for other in store.allTabs where other.isPrivate == tab.isPrivate && SiteKey.host(other.url) == site { apply(to: other) }
        }
    }

    static func percent(_ zoom: Double) -> String { "\(Int((zoom * 100).rounded()))%" }

    private static func menu(for tab: Tab, browser: BrowserViewController) -> [UIMenuElement] {
        guard SiteKey.host(tab.url) != nil, tab.hasWebView, !Reader.isActive(tab) else { return [] }
        let zoom = zoom(for: tab)
        weak let tab = tab, browser = browser
        let change = { (direction: Int) in
            UIAction { _ in
                guard let tab else { return }
                let next = step(zoom, direction)
                set(next, for: tab)
                Toast.show("Page Zoom \(percent(next))", symbol: "textformat.size", in: browser, duration: 1.4)
            }
        }
        let smaller = change(-1), reset = change(0), larger = change(1)
        smaller.title = "Smaller"
        smaller.image = UIImage(systemName: "textformat.size.smaller")
        smaller.accessibilityIdentifier = "menu.zoomOut"
        if zoom <= steps.first! + 0.001 { smaller.attributes = .disabled }
        reset.title = percent(zoom)
        reset.accessibilityLabel = "Page zoom \(percent(zoom)). Reset to 100%"
        reset.accessibilityIdentifier = "menu.zoomReset"
        larger.title = "Larger"
        larger.image = UIImage(systemName: "textformat.size.larger")
        larger.accessibilityIdentifier = "menu.zoomIn"
        if zoom >= steps.last! - 0.001 { larger.attributes = .disabled }
        let row = UIMenu(title: "", options: .displayInline, children: [smaller, reset, larger])
        row.preferredElementSize = .small
        return [row]
    }
}

// MARK: Desktop website

/// Request Desktop / Mobile Website per site (Safari's "Website Settings" switch). The
/// default is WebEngine's (desktop on iPad, mobile on iPhone); a site's choice is
/// applied in the navigation policy (`WebHooks.pagePreferences`).
@MainActor
enum DesktopSite {
    /// Site → wants desktop (true) / mobile (false).
    static let values = SiteValues<Bool>("kite.siteDesktop")

    static var defaultIsDesktop: Bool {
        UIDevice.current.userInterfaceIdiom == .pad && Preferences.shared.requestDesktopOnIPad
    }

    static func install() {
        WebHooks.shared.pagePreferences.append { tab, url, preferences in
            guard let site = SiteKey.host(url), let desktop = values.value(for: site, isPrivate: tab.isPrivate) else { return }
            preferences.preferredContentMode = desktop ? .desktop : .mobile
        }
        PageMenu.register(order: 110) { tab, _ in
            guard let site = SiteKey.host(tab.url), tab.hasWebView else { return [] }
            let desktop = isDesktop(site: site, isPrivate: tab.isPrivate)
            let action = UIAction(title: desktop ? "Request Mobile Website" : "Request Desktop Website",
                                  image: UIImage(systemName: desktop ? "iphone" : "desktopcomputer")) { [weak tab] _ in
                if let tab { toggle(tab) }
            }
            action.accessibilityIdentifier = "menu.desktop"
            return [action]
        }
    }

    static func isDesktop(site: String, isPrivate: Bool) -> Bool {
        values.value(for: site, isPrivate: isPrivate) ?? defaultIsDesktop
    }

    /// Flips the site's mode and reloads the page with it (from the origin: servers
    /// often vary the page on the user agent).
    static func toggle(_ tab: Tab) {
        guard let site = SiteKey.host(tab.url) else { return }
        let desktop = !isDesktop(site: site, isPrivate: tab.isPrivate)
        values.set(desktop == defaultIsDesktop ? nil : desktop, for: site, isPrivate: tab.isPrivate)
        tab.webView?.reloadFromOrigin()
    }
}

// MARK: Picture in Picture

/// Picture in Picture for the page's main video, ported from the Mac
/// (Sources/Kite/Features/PictureInPicture.swift): the playing video, else the largest one,
/// same-origin frames included, through WebKit's `webkitSetPresentationMode` (scripts Kite
/// runs count as a user gesture, which WebKit requires for it). The menu item is there only
/// when the page has a video (in the page menu next to View Page Source).
@MainActor
enum PagePictureInPicture {
    /// The menu entry, filled in when the menu opens (nothing without a video).
    static func menuElements(for tab: Tab, browser: BrowserViewController) -> [UIMenuElement] {
        guard tab.hasWebView, !tab.isBlank else { return [] }
        weak let tab = tab, browser = browser
        return [UIDeferredMenuElement.uncached { completion in
            guard let webView = tab?.webView else { completion([]); return }
            FeatureWorld.run(stateScript, in: webView) { value in
                guard let state = value as? String, state != "none" else { completion([]); return }
                let active = state == "pip"
                let action = UIAction(title: active ? "Exit Picture in Picture" : "Picture in Picture",
                                      image: UIImage(systemName: active ? "pip.exit" : "pip.enter")) { _ in
                    if let webView = tab?.webView { toggle(in: webView, browser: browser) }
                }
                action.accessibilityIdentifier = "menu.pictureInPicture"
                completion([action])
            }
        }]
    }

    private static let videos = """
    var vids = Array.prototype.slice.call(document.querySelectorAll('video'));
    document.querySelectorAll('iframe').forEach(function (f) {
      try { vids = vids.concat(Array.prototype.slice.call(f.contentDocument.querySelectorAll('video'))); } catch (e) {}
    });
    """

    /// "none", "pip" (one is in picture in picture) or "inline".
    static let stateScript = """
    (function () { \(videos)
      if (!vids.length) return 'none';
      return vids.some(function (v) { return v.webkitPresentationMode === 'picture-in-picture'; }) ? 'pip' : 'inline';
    })()
    """

    static let toggleScript = """
    (function () { \(videos)
      if (!vids.length) return 'none';
      var current = vids.find(function (v) { return v.webkitPresentationMode === 'picture-in-picture'; });
      if (current) { current.webkitSetPresentationMode('inline'); return 'inline'; }
      var v = vids.find(function (x) { return !x.paused && x.readyState > 1; });
      if (!v) v = vids.slice().sort(function (a, b) { return b.clientWidth * b.clientHeight - a.clientWidth * a.clientHeight; })[0];
      if (!v.webkitSupportsPresentationMode || !v.webkitSupportsPresentationMode('picture-in-picture')) return 'unsupported';
      v.webkitSetPresentationMode('picture-in-picture');
      return 'pip';
    })()
    """

    static func toggle(in webView: WKWebView, browser: BrowserViewController?, completion: ((String?) -> Void)? = nil) {
        FeatureWorld.run(toggleScript, in: webView) { value in
            let result = value as? String
            if result == "unsupported" || result == "none" {
                Toast.show("Picture in Picture Isn’t Available", symbol: "pip", in: browser, duration: 1.8)
            }
            completion?(result)
        }
    }
}
