import WebKit
import XCTest
@testable import Kite

/// Links on screen (docs/ios-preload.md, "Links"): the page script, the ranking, pressed and
/// hovered links, a tap taking the hidden page over with Back intact, and the drops.
@MainActor
final class PredictLinkTests: PredictTestCase {
    private static let links = """
    <meta name="viewport" content="width=device-width">
    <style>body { margin: 0; font: 16px -apple-system } nav a { margin: 4px } .card { display: block; height: 220px; margin: 12px; background: #eee }</style>
    <nav><a href="/nav1">Home</a><a href="/nav2">About</a></nav>
    <main>
      <a class="card" href="/article"><h2>A long headline about something that happened today</h2></a>
      <p>Read <a href="/p1">1</a> or <a href="/find?q=x">this search</a> or <a href="https://elsewhere.example/">elsewhere</a>.</p>
      <a id="next" href="/next">Next page</a>
      <div style="height: 4000px"></div>
    </main>
    """

    override func setUp() async throws {
        try await super.setUp()
        server.html("/links", Self.links)
        for path in ["/article", "/nav1", "/nav2", "/p1", "/find", "/next", "/other"] {
            server.html(path, "<title>\(path)</title><h1>\(path)</h1><p>\(String(repeating: "words ", count: 200))</p>")
        }
    }

    func testBestLinkOnScreenLoadsHidden() async throws {
        let tab = try await tab(showing: "/links")
        let article = server.url("/article")
        let articlePage = await preloaded(article)
        XCTAssertNotNil(articlePage, "the headline card loads hidden once scrolling stopped")
        XCTAssertEqual(preloader.pageForTesting(article)?.kind, .visible)
        try await Task.sleep(for: .milliseconds(500))
        for path in ["/nav1", "/nav2", "/p1", "/find", "/next"] {
            XCTAssertNil(preloader.pageForTesting(server.url(path)), "\(path) not loaded")
            XCTAssertEqual(server.hits(path), 0, path)
        }

        // Scrolled away: the link left the screen, its page goes.
        _ = await TestBrowser.js(tab, "window.scrollTo(0, 3000); return 1")
        let articleGone = await TestBrowser.wait(timeout: 4) { self.preloader.pageForTesting(article) == nil }
        XCTAssertTrue(articleGone)
        XCTAssertTrue([.offScreen, .replaced].contains(preloader.lastDrop))
    }

    func testPressedLinkIsTakenOverByTheTapAndBackStillWorks() async throws {
        let tab = try await tab(showing: "/links")
        let webView = try XCTUnwrap(tab.webView)
        let next = server.url("/next")
        let usedBefore = Predict.stats["used.press"] ?? 0
        preloader.pressLink(next, in: webView, of: tab)
        let page = await preloaded(next)
        let hidden = try XCTUnwrap(page?.host.webView)
        XCTAssertEqual(page?.kind, .press)
        _ = await TestBrowser.js(tab, "document.getElementById('next').click(); return 1")
        let tookOver = await TestBrowser.wait(timeout: 3) { tab.webView === hidden }
        XCTAssertTrue(tookOver, "the tap took the hidden page over")
        XCTAssertEqual(tab.url?.path, "/next")
        XCTAssertEqual(server.hits("/next"), 1, "loaded once")
        XCTAssertEqual(Predict.stats["used.press"], usedBefore + 1)
        XCTAssertTrue(tab.canGoBack, "the list was carried")
        XCTAssertEqual(hidden.backForwardList.backItem?.url.path, "/links")
        let onScreen = await TestBrowser.wait(timeout: 3) { self.shown(tab) }
        XCTAssertTrue(onScreen)
        tab.goBack()
        let wentBack = await TestBrowser.wait(timeout: 5) { tab.webView?.url?.path == "/links" && tab.webView?.isLoading == false }
        XCTAssertTrue(wentBack, "Back goes to the page it showed")
    }

    func testPressThatBecomesAScrollIsDropped() async throws {
        let tab = try await tab(showing: "/links")
        preloader.timings.pressGrace = 0.3
        let next = server.url("/next")
        preloader.pressLink(next, in: tab.webView!, of: tab)
        let pressed = await started(next)
        XCTAssertNotNil(pressed)
        preloader.pressCancelled(next, in: tab.webView!)
        XCTAssertNil(preloader.pageForTesting(next))
        preloader.pressLink(next, in: tab.webView!, of: tab)
        let pressGone = await TestBrowser.wait(timeout: 2) { self.preloader.pageForTesting(next) == nil }
        XCTAssertTrue(pressGone, "no tap: gone after its grace")
        // Cancelled before its sessionStorage was read: it never starts.
        preloader.pressLink(next, in: tab.webView!, of: tab)
        preloader.pressCancelled(next, in: tab.webView!)
        let late = await started(next)
        XCTAssertNil(late)
    }

    func testTabNavigatingElsewhereDropsItsLinks() async throws {
        let tab = try await tab(showing: "/links")
        let next = server.url("/next")
        preloader.pressLink(next, in: tab.webView!, of: tab)
        let nextPage = await preloaded(next)
        XCTAssertNotNil(nextPage)
        _ = await TestBrowser.js(tab, "location.href = '/other'; return 1")
        let nextGone = await TestBrowser.wait(timeout: 3) { self.preloader.pageForTesting(next) == nil }
        XCTAssertTrue(nextGone)
        XCTAssertEqual(preloader.lastDrop, .stale)
        XCTAssertFalse(Preloader.isHidden(tab.webView!))
    }

    func testPointerRestOnALinkThatCannotBeAnAction() async throws {
        let tab = try await tab(showing: "/links")
        preloader.timings.pageGrace = 0.2
        let article = server.url("/article"), find = server.url("/find?q=x")
        preloader.dropAll()
        preloader.hoverLink(find, in: tab.webView!, of: tab)
        XCTAssertNil(preloader.pageForTesting(find), "a link with a query only gets its connection")
        preloader.hoverLink(article, in: tab.webView!, of: tab)
        let hovered = await started(article)
        XCTAssertEqual(hovered?.kind, .hover)
        preloader.hoverLink(nil, in: tab.webView!, of: tab)
        let hoverGone = await TestBrowser.wait(timeout: 2) { self.preloader.pageForTesting(article) == nil }
        XCTAssertTrue(hoverGone, "the pointer left: gone after its grace")
    }

    func testSearchResultAndNextPageCandidates() async throws {
        let tab = try await tab(showing: "/links")
        preloader.dropAll()
        preloader.linkCandidate(server.url("/p1"), kind: .result, in: tab.webView!, of: tab)
        let result = await started(server.url("/p1"))
        XCTAssertEqual(result?.kind, .result)
        Predict.conditionsForTesting = .init(lowPower: false, thermal: .nominal, background: false, network: (false, true))
        XCTAssertNil(preloader.pageForTesting(server.url("/p1")), "an expensive network keeps only typing and presses")
        preloader.linkCandidate(server.url("/next"), kind: .next, in: tab.webView!, of: tab)
        let next = await started(server.url("/next"))
        XCTAssertNil(next)
        preloader.pressLink(server.url("/next"), in: tab.webView!, of: tab)
        let pressed = await started(server.url("/next"))
        XCTAssertNotNil(pressed, "a pressed link loads on cellular too")
    }

    func testSitesThatHandleTheirOwnLinksAndTypedPages() async throws {
        let tab = try await tab(showing: "/links")
        preloader.dropAll()
        preloader.selfNavigated(tab.webView!)
        preloader.pressLink(server.url("/next"), in: tab.webView!, of: tab)
        let afterSelfNavigation = await started(server.url("/next"))
        XCTAssertNil(afterSelfNavigation, "the site handles its links itself")
        preloader.resetForTesting()
        preloader.allowHTTPForTesting("127.0.0.1")
        preloader.documentEdited(tab.webView!)
        preloader.pressLink(server.url("/next"), in: tab.webView!, of: tab)
        let afterTyping = await started(server.url("/next"))
        XCTAssertNil(afterTyping, "the user typed into the page")
    }

    func testEfficiencyRemovesTheScript() async throws {
        let tab = try await tab(showing: "/links")
        let world = FeatureWorld.world
        let before = try await tab.webView!.evaluateJavaScript("typeof webkit.messageHandlers.kitePreload", in: nil, contentWorld: world)
        XCTAssertEqual(before as? String, "object")
        Preferences.shared.performanceMode = .efficiency
        let after = try await tab.webView!.evaluateJavaScript("typeof webkit.messageHandlers.kitePreload", in: nil, contentWorld: world)
        XCTAssertEqual(after as? String, "undefined")
        XCTAssertFalse(tab.webView!.configuration.userContentController.userScripts.contains { $0.source == LinkPreload.script })
    }

    // MARK: Ranking

    private let viewport = CGSize(width: 390, height: 700)
    private let page = URL(string: "https://news.example/")!

    private func link(_ path: String, y: CGFloat = 200, width: CGFloat = 360, height: CGFloat = 40, headline: Bool = false,
                      chrome: Bool = false, text: Int = 30, image: Bool = false, font: Double = 16) -> LinkRanking.Link {
        LinkRanking.Link(url: URL(string: "https://news.example" + path)!, rect: CGRect(x: 15, y: y, width: width, height: height),
                         area: Double(width * height), font: font, headline: headline, chrome: chrome, text: text, image: image)
    }

    func testRankingPrefersHeadlinesAndCardsWhereTheEyeRests() {
        let card = link("/story", y: 220, height: 220, headline: true, image: true)
        let listEntry = link("/entry", y: 450)
        let inline = link("/inline", y: 300, width: 60, height: 20, text: 8)
        let tiny = link("/2", y: 300, width: 12, height: 20, text: 1)
        let nav = link("/section", y: 10, chrome: true)
        let query = link("/search?q=a", y: 250, height: 200, headline: true)
        let ranked = LinkRanking.rank([inline, tiny, listEntry, nav, query, card], viewport: viewport, page: page, visited: [])
        XCTAssertEqual(ranked.map(\.url.path), ["/story", "/entry", "/inline", "/2"], "no chrome, no link with a query")
        XCTAssertEqual(LinkRanking.picks(ranked).map(\.url.path), ["/story", "/entry"])
        XCTAssertLessThan(LinkRanking.score(inline, viewport: viewport), LinkRanking.firstThreshold, "an inline link alone loads nothing")
    }

    func testRankingSkipsPagesOfTheBackForwardListAndOtherSites() {
        let back = link("/previous", headline: true)
        var other = link("/x", headline: true)
        other.url = URL(string: "https://elsewhere.example/x")!
        let ranked = LinkRanking.rank([back, other], viewport: viewport, page: page, visited: ["https://news.example/previous"])
        XCTAssertTrue(ranked.isEmpty)
        // On a search results page it is the other way round: results on other sites.
        let results = URL(string: "https://www.google.com/search?q=kite")!
        XCTAssertEqual(LinkRanking.rank([other], viewport: viewport, page: results, visited: []).count, 1)
        // A page that only calls itself a search page is none.
        XCTAssertTrue(LinkRanking.rank([other], viewport: viewport, page: URL(string: "https://search.example/search?q=kite")!, visited: []).isEmpty)
    }

    // MARK: What a page cannot make Kite load (security review, finding 1)

    func testOnlyBuiltInEnginesAreSearchResultsPages() {
        for text in ["https://www.google.com/search?q=kite", "https://duckduckgo.com/?q=kite", "https://www.bing.com/search?q=a",
                     "https://search.brave.com/search?q=a", "https://www.youtube.com/results?search_query=a", "https://github.com/search?q=a"] {
            XCTAssertTrue(Preloader.isSearchResults(URL(string: text)!), text)
        }
        for text in ["https://search.example/search?q=kite", "https://example.com/search?query=x", "https://evil.example/results?q=x",
                     "http://www.google.com/search?q=kite", "https://www.google.com/search", "https://www.google.com/maps?q=x"] {
            XCTAssertFalse(Preloader.isSearchResults(URL(string: text)!), text)
        }
    }

    func testLinkRuleForEveryKind() {
        let evil = URL(string: "https://evil.example/article")!
        let google = URL(string: "https://www.google.com/search?q=kite")!
        let victim = URL(string: "https://victim.example/api/settings?email=x")!
        let victimPage = URL(string: "https://victim.example/wiki/Kite")!
        for kind in [Preloader.Kind.press, .next, .result, .hover, .visible] {
            XCTAssertFalse(Preloader.linkLoads(victim, kind: kind, from: evil), "\(kind): another site with a query")
            XCTAssertFalse(Preloader.linkLoads(victimPage, kind: kind, from: evil), "\(kind): another site, not from a results page")
            XCTAssertFalse(Preloader.linkLoads(victim, kind: kind, from: google), "\(kind): a result with a query")
            XCTAssertTrue(Preloader.linkLoads(victimPage, kind: kind, from: google), "\(kind): a result without a query")
            XCTAssertTrue(Preloader.linkLoads(URL(string: "https://evil.example/2")!, kind: kind, from: evil), "\(kind): own site")
            XCTAssertFalse(Preloader.linkLoads(URL(string: "https://evil.example/2?x")!, kind: kind, from: evil), "\(kind): own site, query")
        }
        let nextResults = URL(string: "https://www.google.com/search?q=kite&start=10")!
        XCTAssertTrue(Preloader.linkLoads(nextResults, kind: .next, from: google), "the next results page of an engine")
        XCTAssertFalse(Preloader.linkLoads(nextResults, kind: .press, from: google))
        XCTAssertFalse(Preloader.linkLoads(nextResults, kind: .next, from: evil))
        let thread = URL(string: "https://forum.example/thread?id=7&page=1")!
        XCTAssertTrue(Preloader.linkLoads(URL(string: "https://forum.example/thread?id=7&page=2")!, kind: .next, from: thread), "pagination")
        XCTAssertFalse(Preloader.linkLoads(URL(string: "https://forum.example/vote?id=7&how=up")!, kind: .next, from: thread),
                       "another path with a query, marked next")
    }

    func testCrossSiteLinksOnlyGetTheirConnection() async throws {
        // localhost and 127.0.0.1 are two sites, both on the loopback server.
        preloader.allowHTTPForTesting("localhost")
        server.html("/api/settings", "<p>changed</p>")
        let tab = try await tab(showing: "/links")
        preloader.dropAll()
        let webView = try XCTUnwrap(tab.webView)
        let other = URL(string: "http://localhost:\(server.port)/api/settings?email=x")!
        let otherNoQuery = URL(string: "http://localhost:\(server.port)/article")!
        preloader.pressLink(other, in: webView, of: tab)
        preloader.pressLink(otherNoQuery, in: webView, of: tab)
        preloader.linkCandidate(other, kind: .next, in: webView, of: tab)
        preloader.linkCandidate(otherNoQuery, kind: .result, in: webView, of: tab)
        preloader.hoverLink(other, in: webView, of: tab)
        preloader.pressLink(server.url("/find?q=x"), in: webView, of: tab)
        try await Task.sleep(for: .milliseconds(800))
        let loaded = preloader.pages.map(\.url).filter { $0.host == "localhost" || $0.query != nil }
        XCTAssertTrue(loaded.isEmpty, "nothing of these loads hidden: \(loaded)")
        XCTAssertEqual(server.hits("/api/settings"), 0)
        XCTAssertEqual(server.hits("/find"), 0)
    }

    /// A link's hidden page stays on the link's site: a redirect to another site (an affiliate
    /// "/go/deal", a click counter) drops it before that site is asked (the Mac's rule).
    func testLinkPageRedirectingToAnotherSiteIsDropped() async throws {
        // localhost and 127.0.0.1 are two sites, both on the loopback server; plain http allowed on both.
        preloader.allowHTTPForTesting("localhost")
        server.route("/go", status: 302, headers: ["Location": "http://localhost:\(server.port)/deal"])
        server.route("/here", status: 302, headers: ["Location": "/article"])
        server.html("/deal", "<p>deal</p>")
        let tab = try await tab(showing: "/links")
        preloader.dropAll()
        let go = server.url("/go")
        preloader.pressLink(go, in: tab.webView!, of: tab)
        let dropped = await TestBrowser.wait(timeout: 10) { self.server.hits("/go") > 0 && self.preloader.pageForTesting(go) == nil }
        XCTAssertTrue(dropped, "the cross-site redirect dropped the page")
        XCTAssertEqual(preloader.lastDrop, .unsafe)
        XCTAssertEqual(server.hits("/deal"), 0, "the other site was never asked")
        // A redirect on the same site is fine.
        let here = server.url("/here")
        preloader.pressLink(here, in: tab.webView!, of: tab)
        let page = await preloaded(here)
        XCTAssertNotNil(page, "a same-site redirect keeps the page")
    }

    /// Same-site viewer routes (Instagram Stories, Netflix watch / browse / SwitchProfile) are
    /// never loaded hidden: cold they break, and they can change the session of the open tab.
    func testViewerRoutesOfTheSameSiteDoNotLoad() async throws {
        server.html("/watch/81", "<p>video</p>")
        server.html("/stories/kite", "<p>story</p>")
        let tab = try await tab(showing: "/links")
        preloader.dropAll()
        for path in ["/watch/81", "/stories/kite"] {
            preloader.pressLink(server.url(path), in: tab.webView!, of: tab)
            let started = await started(server.url(path))
            XCTAssertNil(started, path)
            XCTAssertEqual(server.hits(path), 0, path)
        }
    }

    func testRelNextOnAShortPageToAnotherSiteDoesNotLoad() async throws {
        preloader.allowHTTPForTesting("localhost")
        server.html("/api/settings", "<p>changed</p>")
        server.html("/short", """
        <link rel="next" href="http://localhost:\(server.port)/api/settings?email=x">
        <p>short</p>
        """)
        _ = try await tab(showing: "/short")
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(server.hits("/api/settings"), 0, "a page's rel=next to another site is not loaded")
        XCTAssertTrue(preloader.pages.isEmpty)
    }

    func testPressesCountTowardTheRateLimit() async throws {
        let tab = try await tab(showing: "/links")
        preloader.dropAll()
        preloader.timings.rateLimit = 0
        preloader.pressLink(server.url("/next"), in: tab.webView!, of: tab)
        let pressed = await started(server.url("/next"))
        XCTAssertNil(pressed, "a press is a load like any other")
    }

    func testHiddenLoadsSaySoAndTheTabsOwnDoNot() async throws {
        let tab = try await tab(showing: "/links")
        XCTAssertNil(server.requestHeaders("/links").last?["sec-purpose"], "an ordinary load")
        preloader.dropAll()
        preloader.pressLink(server.url("/next"), in: tab.webView!, of: tab)
        // The request is enough (a press's page goes unused after a few seconds).
        let asked = await TestBrowser.wait(timeout: 20) { !self.server.requestHeaders("/next").isEmpty }
        XCTAssertTrue(asked, "the pressed link was loaded hidden")
        XCTAssertEqual(server.requestHeaders("/next").first?["sec-purpose"], Preloader.purpose)
    }

    func testSecondPickNeedsAStrongerScore() {
        let first = link("/a", y: 250, height: 200, headline: true)
        let weak = link("/b", y: 600, width: 100, height: 30, text: 10)
        XCTAssertEqual(LinkRanking.picks(LinkRanking.rank([first, weak], viewport: viewport, page: page, visited: [])).count, 1)
    }

    func testLinkFromScriptMessage() {
        let parsed = LinkRanking.Link(["href": "https://news.example/a", "x": 1, "y": 2, "w": 3, "h": 4, "area": 12, "font": 20,
                                       "headline": true, "chrome": false, "text": 25, "image": true, "full": false])
        XCTAssertEqual(parsed?.rect, CGRect(x: 1, y: 2, width: 3, height: 4))
        XCTAssertEqual(parsed?.font, 20)
        XCTAssertEqual(parsed?.headline, true)
        XCTAssertEqual(parsed?.full, false)
        XCTAssertNil(LinkRanking.Link(["x": 1]))
    }
}
