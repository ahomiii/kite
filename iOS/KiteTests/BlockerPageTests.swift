import XCTest
@testable import Kite

/// The ad blocker inside the app on iOS, end to end and offline: real tabs of the app's
/// window, the bundled lists, pages from a loopback server (which proves a blocked request
/// never arrived) or `loadSimulatedRequest` (blocked requests go to hosts that are never
/// contacted when blocking works).
@MainActor
final class BlockerPageTests: XCTestCase {
    static var server: LoopbackServer!

    override func setUp() async throws {
        try await super.setUp()
        if Self.server == nil {
            let server = try LoopbackServer()
            try await server.start()
            server.html("/native", """
            <!doctype html><html><head><title>native</title></head><body>
            <div id="content">content</div>
            <script>window.adLoaded = 'blocked'; window.pixel = 'pending';</script>
            <script src="/script/oneAds.js"></script>
            <img id="pixel" src="/allowed/pixel.gif" onload="window.pixel='loaded'" onerror="window.pixel='error'">
            </body></html>
            """)
            server.script("/script/oneAds.js", "window.adLoaded = 'loaded';")
            server.html("/landing", "<!doctype html><title>landing</title><p>landing</p>")
            server.redirect("/redirect", to: "/landing?utm_source=redirect&keep=1")
            server.html("/links", """
            <!doctype html><title>links</title>
            <a id="link" href="/landing?gclid=abc&q=kite&utm_medium=email#top">link</a>
            """)
            Self.server = server
        }
        // Everything in place: native lists, advanced engine, generic index, popup tables.
        await WebEngine.shared.blocker.whenSettled()
        XCTAssertTrue(Preferences.shared.adBlocking)
    }

    var server: LoopbackServer { Self.server }

    // MARK: Network rules, counter

    func testNetworkRuleBlocksRequestAndCounts() async throws {
        let tab = try await TestBrowser.openTab()
        defer { TestBrowser.close(tab) }
        server.reset()
        let loaded = await TestBrowser.load(tab, URL(string: "\(server.base)/native")!)
        XCTAssertTrue(loaded)
        let state = await TestBrowser.js(tab, "return window.adLoaded + ' ' + window.pixel")
        XCTAssertEqual(server.hits("/script/oneAds.js"), 0, "the generic rule `/script/oneAds.js` stopped the request before it left")
        XCTAssertEqual(server.hits("/allowed/pixel.gif"), 1, "an ordinary request from the same page went out")
        XCTAssertTrue(state.hasPrefix("blocked"), state)
        // The private delegate callback fires on iOS and feeds the tab's counter.
        let counted = await TestBrowser.wait(timeout: 3) { tab.blockedCount >= 1 }
        XCTAssertTrue(counted, "_webView:contentRuleListWithIdentifier:performedAction:forURL: counted the block (count \(tab.blockedCount))")
        XCTAssertEqual(Shields.state(for: tab).blockedCount, tab.blockedCount)
        XCTAssertEqual(Shields.state(for: tab).badgeText, "\(tab.blockedCount) blocked")

        // A new page resets the count.
        await TestBrowser.load(tab, URL(string: "\(server.base)/landing")!)
        XCTAssertEqual(tab.blockedCount, 0, "a new page starts at 0")
    }

    static let adPage = """
    <!doctype html><html><head><title>ads</title></head><body>
    <div class="ad-slot-wrapper" id="generic" style="height:90px">advertisement</div>
    <div id="onetrust-banner-sdk" style="height:60px">We use cookies</div>
    <div id="content">content</div>
    <img src="https://ad.depo.hu/banner.gif"><img src="https://securepubads.g.doubleclick.net/tag/js/gpt.js">
    <script src="https://kite-selftest.invalid/script/oneAds.js"></script>
    </body></html>
    """

    func testCosmeticAndListRulesOnSimulatedSite() async throws {
        let tab = try await TestBrowser.openTab()
        defer { TestBrowser.close(tab) }
        let loaded = await TestBrowser.load(tab, html: Self.adPage, as: "https://www.kite-blocker-test.example/article")
        XCTAssertTrue(loaded)
        let hidden = await TestBrowser.wait(timeout: 3) { await TestBrowser.display(tab, "generic") == "none" }
        XCTAssertTrue(hidden, "generic hiding rule `##.ad-slot-wrapper` (GenericCosmetics) hid the ad")
        let content = await TestBrowser.display(tab, "content")
        XCTAssertNotEqual(content, "none", "content stays")
        let banner = await TestBrowser.wait(timeout: 3) { await TestBrowser.display(tab, "onetrust-banner-sdk") == "none" }
        XCTAssertTrue(banner, "EasyList Cookie hid the OneTrust banner")
        let counted = await TestBrowser.wait(timeout: 3) { tab.blockedCount >= 3 }
        XCTAssertTrue(counted, "doubleclick (AdGuard Base), ad.depo.hu (Hufilter) and the generic path rule counted: \(tab.blockedCount)")
    }

    func testSiteSpecificCosmeticRule() async throws {
        let tab = try await TestBrowser.openTab()
        defer { TestBrowser.close(tab) }
        await TestBrowser.load(tab, html: "<!doctype html><body><div class='sidebar-brandlab' id='t'>ad</div><div id='content'>c</div></body>",
                               as: "https://hvg.hu/")
        let target = await TestBrowser.display(tab, "t")
        let content = await TestBrowser.display(tab, "content")
        XCTAssertEqual(target, "none", "Kite's local rule `hvg.hu##.sidebar-brandlab`")
        XCTAssertNotEqual(content, "none")
    }

    // MARK: Scriptlets

    func testScriptletsRunAtDocumentStartUnderStrictCSP() async throws {
        let tab = try await TestBrowser.openTab()
        defer { TestBrowser.close(tab) }
        let html = """
        <!doctype html><html><head>
        <meta http-equiv="Content-Security-Policy" content="script-src 'nonce-t'; style-src 'self'">
        </head><body><div id="content">video</div>
        <script nonce="t">
          window.ytInitialPlayerResponse = { adPlacements: [1], playerAds: [2], adSlots: [3], videoDetails: { videoId: 'v' } };
          window.result = JSON.stringify({
            adPlacements: window.ytInitialPlayerResponse.adPlacements === undefined,
            playerAds: window.ytInitialPlayerResponse.playerAds === undefined,
            videoKept: window.ytInitialPlayerResponse.videoDetails.videoId === 'v'
          });
        </script></body></html>
        """
        await TestBrowser.load(tab, html: html, as: "https://www.youtube.com/watch?v=kitetest")
        let result = await TestBrowser.js(tab, "return window.result || 'null'")
        XCTAssertTrue(result.contains("\"adPlacements\":true") && result.contains("\"playerAds\":true"),
                      "youtube.com `set-constant` scriptlets ran before the page's inline script: \(result)")
        XCTAssertTrue(result.contains("\"videoKept\":true"), result)
    }

    // MARK: Popups

    func testPopupRules() async throws {
        let blocker = WebEngine.shared.blocker
        XCTAssertFalse(blocker.shouldAllowPopup(url: URL(string: "https://35.10.20.30/x")!, opener: URL(string: "https://www.example.org/")!),
                       "Kite's local `$popup,third-party` rule for 35.x.x.x addresses (in bundled and downloaded rules)")
        XCTAssertTrue(blocker.shouldAllowPopup(url: URL(string: "https://en.wikipedia.org/wiki/Ad")!, opener: URL(string: "https://www.example.org/")!))

        let preferences = Preferences.shared
        let saved = preferences.blockPopups
        defer { preferences.blockPopups = saved }

        // Pop-ups allowed in Settings: ad pop-ups are still refused (no empty tab). The page's
        // own script opens them while it loads (no user gesture; app-run JavaScript counts as one).
        preferences.blockPopups = false
        let tab = try await TestBrowser.openTab()
        let store = tab.store!
        let before = store.visibleTabs.count
        await TestBrowser.load(tab, html: """
        <!doctype html><title>opener</title>
        <script>window.ad = String(window.open('https://35.10.20.30/landing') === null);</script>
        """, as: "https://www.kite-popup-test.example/")
        let ad = await TestBrowser.js(tab, "return window.ad")
        XCTAssertEqual(ad, "true", "the ad pop-up was refused")
        XCTAssertEqual(store.visibleTabs.count, before, "no tab for the refused pop-up")
        let ok = await TestBrowser.js(tab, "return String(window.open('about:blank') !== null)")
        XCTAssertEqual(ok, "true", "an ordinary pop-up opens")
        let opened = await TestBrowser.wait(timeout: 2) { store.visibleTabs.count == before + 1 }
        XCTAssertTrue(opened, "as a new tab")
        if opened, let popup = store.visibleTabs.first(where: { $0.opener === tab }) { TestBrowser.close(popup) }
        TestBrowser.close(tab)

        // Block Pop-ups on (default): WebKit refuses pop-ups the page opens without a tap.
        preferences.blockPopups = true
        let second = try await TestBrowser.openTab()
        defer { TestBrowser.close(second) }
        let count = store.visibleTabs.count
        await TestBrowser.load(second, html: """
        <!doctype html><title>opener</title>
        <script>window.blocked = String(window.open('about:blank') === null);</script>
        """, as: "https://www.kite-popup-test.example/2")
        let blocked = await TestBrowser.js(second, "return window.blocked")
        XCTAssertEqual(blocked, "true", "Block Pop-ups stops window.open without a user gesture")
        XCTAssertEqual(store.visibleTabs.count, count)
    }

    // MARK: Per-site switch, global switch, cookie notices

    func testPerSiteSwitch() async throws {
        let tab = try await TestBrowser.openTab()
        defer {
            WebEngine.shared.blocker.setEnabled(true, for: "127.0.0.1", persistent: true)
            TestBrowser.close(tab)
        }
        await TestBrowser.load(tab, URL(string: "\(server.base)/native")!)
        XCTAssertEqual(SiteBlocking.site(of: tab), "127.0.0.1")
        XCTAssertTrue(SiteBlocking.isOn(for: tab))
        XCTAssertEqual(SiteBlocking.menuTitle(for: tab), "Turn Off Ad Blocker for 127.0.0.1")
        let browser = try await TestBrowser.browser()
        let items = ShieldsMenu.items(for: tab, browser: browser).compactMap { $0 as? UIAction }
        XCTAssertEqual(items.map(\.title), ["Turn Off Ad Blocker", "Privacy Report"], "the switch, then the report while something was blocked")
        XCTAssertTrue(items.last?.subtitle?.contains("blocked on this page") ?? false, "the report shows the page's count: \(items.map(\.subtitle))")

        // Off: the reload loads the ad, nothing is counted.
        server.reset()
        SiteBlocking.set(false, for: tab)
        await TestBrowser.waitForLoad(tab, settle: 0.3) { $0 != nil }
        let off = await TestBrowser.wait(timeout: 5) { self.server.hits("/script/oneAds.js") == 1 }
        XCTAssertTrue(off, "blocking off → the ad request went out (\(server.hits))")
        XCTAssertFalse(SiteBlocking.isOn(for: tab))
        XCTAssertTrue(WebEngine.shared.blocker.disabledSites.contains("127.0.0.1"), "persisted for a normal tab")
        XCTAssertEqual(tab.blockedCount, 0)
        XCTAssertEqual(Shields.state(for: tab).badgeText, "Ad Blocker Off")
        XCTAssertEqual(ShieldsMenu.items(for: tab, browser: browser).compactMap { ($0 as? UIAction)?.title }, ["Turn On Ad Blocker"])

        // On again: blocked again in the same tab.
        server.reset()
        SiteBlocking.set(true, for: tab)
        await TestBrowser.waitForLoad(tab, settle: 0.5) { $0 != nil }
        XCTAssertGreaterThanOrEqual(server.hits("/native"), 1, "reloaded")
        XCTAssertEqual(server.hits("/script/oneAds.js"), 0, "blocking on again")
        XCTAssertFalse(WebEngine.shared.blocker.disabledSites.contains("127.0.0.1"))
    }

    func testPerSiteSwitchInPrivateTabIsSessionOnly() async throws {
        let tab = try await TestBrowser.openTab(isPrivate: true)
        await TestBrowser.load(tab, html: Self.adPage, as: "https://www.kite-private-test.example/")
        XCTAssertTrue(SiteBlocking.isOn(for: tab))
        SiteBlocking.set(false, for: tab)
        XCTAssertFalse(SiteBlocking.isOn(for: tab))
        XCTAssertTrue(WebEngine.shared.blocker.isEnabled(for: "www.kite-private-test.example"), "normal tabs never see a private choice")
        XCTAssertFalse(WebEngine.shared.blocker.disabledSites.contains("kite-private-test.example"), "never written to disk")
        let browser = try await TestBrowser.browser()
        let subtitle = ShieldsMenu.items(for: tab, browser: browser).compactMap { ($0 as? UIAction)?.subtitle }.first ?? ""
        XCTAssertTrue(subtitle.contains("private session"), subtitle)
        // Closing the last private tab forgets it.
        TestBrowser.close(tab)
        XCTAssertTrue(WebEngine.shared.blocker.isEnabled(for: "www.kite-private-test.example", isPrivate: true))
        tab.store?.setPrivate(false)
        if let browser = BrowserViewController.all.first, browser.store.isPrivate { browser.store.setPrivate(false) }
    }

    func testGlobalSwitchDetachesAndReattaches() async throws {
        let preferences = Preferences.shared
        let tab = try await TestBrowser.openTab()
        defer {
            preferences.adBlocking = true
            TestBrowser.close(tab)
        }
        await TestBrowser.load(tab, URL(string: "\(server.base)/native")!)
        server.reset()
        preferences.adBlocking = false
        XCTAssertFalse(SiteBlocking.isAvailable(for: tab))
        let browser = try await TestBrowser.browser()
        XCTAssertTrue(ShieldsMenu.items(for: tab, browser: browser).isEmpty, "no ad-blocker items while it is off in Settings")
        tab.reload()
        await TestBrowser.waitForLoad(tab, settle: 0.3) { $0 != nil }
        let off = await TestBrowser.wait(timeout: 5) { self.server.hits("/script/oneAds.js") == 1 }
        XCTAssertTrue(off, "Settings ▸ Block Ads off applies to open tabs (\(server.hits))")
        server.reset()
        preferences.adBlocking = true
        tab.reload()
        await TestBrowser.waitForLoad(tab, settle: 0.5) { $0 != nil }
        XCTAssertGreaterThanOrEqual(server.hits("/native"), 1)
        XCTAssertEqual(server.hits("/script/oneAds.js"), 0, "and on again")
    }

    func testCookieNoticeSetting() async throws {
        let preferences = Preferences.shared
        defer { preferences.blockCookieBanners = true }
        preferences.blockCookieBanners = false
        let tab = try await TestBrowser.openTab()
        defer { TestBrowser.close(tab) }
        await TestBrowser.load(tab, html: Self.adPage, as: "https://www.kite-cookie-test.example/", settle: 0.6)
        let banner = await TestBrowser.display(tab, "onetrust-banner-sdk")
        XCTAssertNotEqual(banner, "none", "Hide Cookie Notices off: the banner stays")
        let ad = await TestBrowser.display(tab, "generic")
        XCTAssertEqual(ad, "none", "ads are still hidden")
    }

    // MARK: Privacy report

    func testPrivacyReportRecordsNormalTabsOnly() async throws {
        let report = PrivacyReportStore.shared
        await report.settle()
        let today = PrivacyReportStore.day(for: Date())
        let before = report.model.days[today]?.total ?? 0

        let tab = try await TestBrowser.openTab()
        await TestBrowser.load(tab, html: Self.adPage, as: "https://www.kite-report-test.example/")
        _ = await TestBrowser.wait(timeout: 3) { tab.blockedCount >= 3 }
        let blocked = tab.blockedCount
        TestBrowser.close(tab)
        await report.settle()
        let day = report.model.days[today]
        XCTAssertEqual((day?.total ?? 0) - before, blocked, "each blocked request recorded once")
        XCTAssertGreaterThanOrEqual(day?.trackers["doubleclick.net"] ?? 0, 1, "by tracker domain: \(day?.trackers ?? [:])")
        XCTAssertGreaterThanOrEqual(day?.sites["kite-report-test.example"] ?? 0, 1, "and site")
        let summary = report.summary()
        XCTAssertTrue(summary.topTrackers.contains { $0.name == "doubleclick.net" })
        XCTAssertGreaterThanOrEqual(DataSources.privacyReport().blockedLast7Days, blocked)

        let privateTab = try await TestBrowser.openTab(isPrivate: true)
        let totalBefore = report.model.days[today]?.total ?? 0
        await TestBrowser.load(privateTab, html: Self.adPage, as: "https://www.kite-report-private.example/")
        _ = await TestBrowser.wait(timeout: 3) { privateTab.blockedCount >= 3 }
        XCTAssertGreaterThanOrEqual(privateTab.blockedCount, 3, "private tabs are blocked too")
        TestBrowser.close(privateTab)
        await report.settle()
        XCTAssertEqual(report.model.days[today]?.total ?? 0, totalBefore, "private tabs leave no record")
        XCTAssertNil(report.model.days[today]?.sites["kite-report-private.example"])
        if let browser = BrowserViewController.all.first, browser.store.isPrivate { browser.store.setPrivate(false) }
    }

    // MARK: Link Tracking Protection in a tab

    func testLinkTrackingProtectionInTabs() async throws {
        let tab = try await TestBrowser.openTab()
        defer { TestBrowser.close(tab) }
        XCTAssertEqual(LinkTrackingProtection.mode, .allBrowsing, "on everywhere by default")

        // A URL the app loads (typed, pasted, opened from another app): `Tab.load`.
        await TestBrowser.load(tab, URL(string: "\(server.base)/links")!)
        server.reset()
        tab.load(URL(string: "\(server.base)/landing?utm_source=news&id=5&fbclid=abc")!)
        await TestBrowser.waitForLoad(tab, settle: 0.1) { $0?.path == "/landing" }
        _ = await TestBrowser.wait(timeout: 3) { tab.webView?.url?.query == "id=5" }
        XCTAssertEqual(tab.webView?.url?.query, "id=5")
        XCTAssertEqual(server.hits.filter { $0.hasPrefix("/landing") }, ["/landing?id=5"], "the server never saw the identifiers")

        // A link on a page.
        await TestBrowser.load(tab, URL(string: "\(server.base)/links")!)
        server.reset()
        _ = await TestBrowser.js(tab, "document.getElementById('link').click(); return 'ok'")
        let clicked = await TestBrowser.wait(timeout: 5) { tab.webView?.url?.path == "/landing" && tab.webView?.isLoading == false }
        XCTAssertTrue(clicked)
        XCTAssertEqual(tab.webView?.url?.query, "q=kite")
        XCTAssertEqual(tab.webView?.url?.fragment, "top")
        XCTAssertEqual(server.hits.filter { $0.hasPrefix("/landing") }, ["/landing?q=kite"])

        // A server redirect keeps its parameters (the site may need them).
        server.reset()
        await TestBrowser.load(tab, URL(string: "\(server.base)/redirect")!)
        _ = await TestBrowser.wait(timeout: 3) { tab.webView?.url?.path == "/landing" }
        XCTAssertEqual(tab.webView?.url?.query, "utm_source=redirect&keep=1")

        // A page's own script navigation is left alone too.
        await TestBrowser.load(tab, URL(string: "\(server.base)/links")!)
        _ = await TestBrowser.js(tab, "location.href = '/landing?utm_campaign=js'; return 'ok'")
        _ = await TestBrowser.wait(timeout: 3) { tab.webView?.url?.path == "/landing" && tab.webView?.isLoading == false }
        XCTAssertEqual(tab.webView?.url?.query, "utm_campaign=js")

        // Off: nothing is stripped.
        let saved = LinkTrackingProtection.mode
        LinkTrackingProtection.mode = .off
        defer { LinkTrackingProtection.mode = saved }
        tab.load(URL(string: "\(server.base)/landing?gclid=1")!)
        await TestBrowser.waitForLoad(tab, settle: 0.1) { $0?.query == "gclid=1" }
        XCTAssertEqual(tab.webView?.url?.query, "gclid=1")

        // Private Browsing only: normal tabs keep the parameters.
        LinkTrackingProtection.mode = .privateBrowsing
        tab.load(URL(string: "\(server.base)/landing?fbclid=2")!)
        await TestBrowser.waitForLoad(tab, settle: 0.1) { $0?.query == "fbclid=2" }
        XCTAssertEqual(tab.webView?.url?.query, "fbclid=2")
    }
}
