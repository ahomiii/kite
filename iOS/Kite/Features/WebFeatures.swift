import UIKit
import WebKit

/// The web features (what Safari's page menu and web content do): Reader, Find on Page,
/// page zoom, desktop websites, share / PDF / web archive / print, downloads, link & image
/// menus, permissions, error pages, HTTP auth, other-app links, Safari identity, Handoff,
/// Web Inspector, page source, picture in picture, reload options, appearance, closing
/// unused tabs, Spotlight.
@MainActor
enum WebFeatures {
    static func install() {
        MediaCompat.install()
        Reader.install()
        FindOnPage.install()
        PageZoom.install()
        DesktopSite.install()
        Share.install()
        Downloads.install()
        ContextMenus.install()
        SitePermissions.install()
        ErrorPages.install()
        Handoff.install()
        WebInspector.install()
        PageSource.install()
        ReloadOptions.install()
        Appearance.install()
        AutoCloseTabs.install()
        SpotlightIndex.install()
        #if DEBUG
        WebFeatureScenarios.installIfRequested()
        #endif
    }
}

#if DEBUG
/// UI-test scenarios (`-KiteScenario <name>`): put the app in a state the screenshot
/// tests capture without network or the chrome's buttons (which other parts own).
@MainActor
enum WebFeatureScenarios {
    private static var started = false

    static func installIfRequested() {
        guard let name = UserDefaults.standard.string(forKey: "KiteScenario"), !name.isEmpty else { return }
        NotificationCenter.default.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard !started, let scene = note.object as? UIWindowScene, let browser = Handoff.browser(of: scene) else { return }
                started = true
                if UserDefaults.standard.bool(forKey: "KiteScenarioDark") { browser.view.window?.overrideUserInterfaceStyle = .dark }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { run(name, in: browser) }
            }
        }
    }

    static let articleURL = URL(string: "https://kite.test/2026/kites")!

    static var articleHTML: String {
        let paragraph = """
        A kite is a tethered heavier-than-air craft with wing surfaces that react against the air to create lift and drag. \
        The kite's flying line holds it at the right angle to the wind, and the bridle sets where the line pulls. \
        Children fly them on beaches; engineers use them to lift sensors, pull ships and generate electricity high above the ground.
        """
        let body = (1...9).map { "<p>\(paragraph) Paragraph \($0) explores another corner of the craft, from the history of paper kites in China to modern foil designs.</p>" }.joined()
        return """
        <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        <title>The Quiet Craft of Kites</title></head><body style="font: 16px -apple-system; margin: 16px">
        <nav><a href="/">Home</a> · <a href="/news">News</a> · <a href="https://kite.test/download.zip" id="dl">Download</a></nav>
        <article><h1>The Quiet Craft of Kites</h1><p class="byline">By Ada Wind</p>
        <img src="data:image/svg+xml;utf8,<svg xmlns='http://www.w3.org/2000/svg' width='600' height='300'><rect width='600' height='300' fill='%23434fcf'/></svg>" alt="A kite" style="width:100%">
        \(body)</article><footer>© Kite Test</footer></body></html>
        """
    }

    /// A blank selected tab with a web view, showing `html` at `url` (no network).
    static func show(_ html: String, at url: URL, in browser: BrowserViewController) -> Tab {
        let tab = browser.store.selected ?? browser.store.open(nil)
        let webView = tab.ensureWebView()
        webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: html)
        return tab
    }

    static func whenFinished(_ tab: Tab, _ body: @escaping @MainActor () -> Void) {
        var done = false
        WebHooks.shared.didFinish.append { finished in
            guard !done, finished === tab else { return }
            done = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { body() }
        }
    }

    static func run(_ name: String, in browser: BrowserViewController) {
        switch name {
        case "article":
            _ = show(articleHTML, at: articleURL, in: browser)
        case "open":
            if let text = UserDefaults.standard.string(forKey: "KiteScenarioURL"), let url = URL(string: text) {
                (browser.store.selected ?? browser.store.open(nil)).load(url)
            }
        case "reader":
            let tab = show(articleHTML, at: articleURL, in: browser)
            var entered = false
            tab.observe { tab, change in
                guard change == .navigation, !entered, Reader.isAvailable(tab), !Reader.isActive(tab) else { return }
                entered = true
                Reader.enter(tab)
            }
        case "reader-sepia":
            Reader.theme = .sepia
            Reader.font = .serif
            run("reader", in: browser)
        case "find":
            let tab = show(articleHTML, at: articleURL, in: browser)
            whenFinished(tab) { FindOnPage.present(in: browser, query: "kite") }
        case "error-offline":
            let tab = browser.store.selected ?? browser.store.open(nil)
            tab.ensureWebView()
            let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet,
                                userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "https://www.example.com/news")!])
            ErrorPages.show(error, in: tab)
        case "error-host":
            let tab = browser.store.selected ?? browser.store.open(nil)
            tab.load(URL(string: "http://127.0.0.1:61234/")!)
        case "error-cert":
            let tab = browser.store.selected ?? browser.store.open(nil)
            tab.ensureWebView()
            let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted,
                                userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "https://self-signed.kite.test/")!])
            ErrorPages.show(error, in: tab, testFingerprint: Data(repeating: 7, count: 32))
        case "downloads":
            // Earlier runs' files would take the names ("Kite Field Guide 2.pdf").
            Downloads.shared.removeAllForTesting(filesStartingWith: ["Kite Field Guide", "flight-log"])
            _ = Downloads.shared.saveFile(Data(repeating: 1, count: 2_400_000), name: "Kite Field Guide.pdf",
                                          source: URL(string: "https://kite.test/guide.pdf"), isPrivate: false)
            _ = Downloads.shared.saveFile(Data(repeating: 2, count: 18_000), name: "flight-log.csv",
                                          source: URL(string: "https://kite.test/log.csv"), isPrivate: false)
            Downloads.shared.addTestItem(name: "wind-tunnel-video.mov", received: 31_000_000, total: 84_000_000)
            Panels.showDownloads(browser)
        case "permission":
            // Earlier runs may have remembered an answer for the site.
            for kind in SitePermissions.Kind.allCases { SitePermissions.set(.ask, kind, site: "meet.example.com", isPrivate: false) }
            let tab = show(articleHTML, at: URL(string: "https://meet.example.com/room")!, in: browser)
            whenFinished(tab) {
                Task { _ = await SitePermissions.request([.camera, .microphone], site: "meet.example.com", tab: tab) }
            }
        case "auth":
            let tab = show("<p>", at: URL(string: "https://intranet.kite.test/")!, in: browser)
            whenFinished(tab) {
                let space = URLProtectionSpace(host: "intranet.kite.test", port: 443, protocol: "https", realm: "Team Wiki",
                                               authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
                Task { _ = await ErrorPages.askCredentials(space, failures: 0, proposed: nil, in: browser) }
            }
        case "external":
            let tab = show(articleHTML, at: articleURL, in: browser)
            whenFinished(tab) {
                FeatureWorld.run("location.href = 'itms-apps://apps.apple.com/app/id1'", in: tab.webView!)
            }
        case "toast":
            _ = show(articleHTML, at: articleURL, in: browser)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                Toast.show("Downloading “Kite Field Guide.pdf”", symbol: "arrow.down.circle", in: browser, actionTitle: "Show", duration: 30)
            }
        case "page-source":
            let tab = show(articleHTML, at: articleURL, in: browser)
            whenFinished(tab) { PageSource.show(tab, in: browser) }
        case "site-data":
            let cookies = ["apple.com", "github.com", "wikipedia.org", "nytimes.com", "theverge.com", "bbc.com", "figma.com"].compactMap {
                HTTPCookie(properties: [.domain: "." + $0, .path: "/", .name: "kite", .value: "1", .expires: Date().addingTimeInterval(3600)])
            }
            let store = WKWebsiteDataStore.default().httpCookieStore
            let group = DispatchGroup()
            for cookie in cookies { group.enter(); store.setCookie(cookie) { group.leave() } }
            // Over a page, as when it's opened from Settings while browsing.
            let tab = show(articleHTML, at: articleURL, in: browser)
            group.enter()
            whenFinished(tab) { group.leave() }
            group.notify(queue: .main) {
                MainActor.assumeIsolated {
                    let navigation = UINavigationController(rootViewController: SiteDataViewController())
                    navigation.view.tintColor = Design.accent
                    browser.presentOnTop(navigation)
                }
            }
        case "downloads-paused":
            Downloads.shared.addTestItem(name: "Kite Field Guide.pdf", received: 9_400_000, total: 24_000_000, paused: true)
            Downloads.shared.addTestItem(name: "wind-tunnel-video.mov", received: 31_000_000, total: 84_000_000)
            Panels.showDownloads(browser)
        case "settings":
            Panels.showSettings(browser)
        default: break
        }
    }
}

extension Downloads {
    /// A download in progress, for screenshots.
    func addTestItem(name: String, received: Int64, total: Int64, paused: Bool = false) {
        let item = Item(filename: name, source: URL(string: "https://kite.test/" + name), isPrivate: false)
        item.received = received
        item.total = total
        if paused { item.state = .paused }
        appendForTesting(item)
    }
}
#endif
