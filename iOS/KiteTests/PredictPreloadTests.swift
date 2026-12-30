import WebKit
import XCTest
@testable import Kite

/// The preload engine (docs/ios-preload.md): typing guesses load hidden and a tab takes them
/// over; wrong guesses go on time; every hard rule; budget and rate limits.
@MainActor
final class PredictPreloadTests: PredictTestCase {
    // MARK: Efficiency

    func testEfficiencyLoadsNothingAndAddsNoScript() async throws {
        Preferences.shared.performanceMode = .efficiency
        server.html("/a", "<p>a</p>")
        XCTAssertFalse(Predict.allowed)
        let tab = newTab()
        preloader.preloadPages([server.url("/a")], in: store, load: [true])
        XCTAssertNil(preloader.pageForTesting(server.url("/a")))
        XCTAssertFalse(Preloader.adopt(server.url("/a"), into: tab))
        browser.navigate(server.url("/a").absoluteString)
        await TestBrowser.wait(timeout: 20) { tab.webView.map { !$0.isLoading && $0.url?.path == "/a" } ?? false }
        XCTAssertEqual(server.hits("/a"), 1, "loaded once, by the tab")
        let script = try await tab.webView!.evaluateJavaScript("typeof window.__kitePreload", in: nil, contentWorld: FeatureWorld.world)
        XCTAssertEqual(script as? String, "undefined", "no link script in Efficiency")
    }

    func testSwitchingToEfficiencyDropsEverything() async throws {
        server.html("/a", "<p>a</p>")
        _ = newTab()
        preloader.preloadPages([server.url("/a")], in: store, load: [true])
        XCTAssertNotNil(preloader.pageForTesting(server.url("/a")))
        Preferences.shared.performanceMode = .efficiency
        XCTAssertNil(preloader.pageForTesting(server.url("/a")))
        XCTAssertEqual(preloader.lastDrop, .mode)
    }

    // MARK: Typing

    func testTypedGuessLoadsHiddenAndTheTabTakesItOver() async throws {
        server.html("/page", "<title>Page</title><p>hello</p>")
        let url = server.url("/page")
        let tab = newTab()
        let tabs = store.allTabs.count
        var commits = 0
        WebHooks.shared.didCommit.append { committed in if committed === tab { commits += 1 } }
        let loadedBefore = Predict.stats["loaded.bar"] ?? 0, usedBefore = Predict.stats["used.bar"] ?? 0
        preloader.preloadPages([url], in: store, load: [true])
        let page = await preloaded(url)
        let hidden = try XCTUnwrap(page?.host.webView)
        XCTAssertEqual(store.allTabs.count, tabs, "a hidden page is in no tab list")
        XCTAssertNil(hidden.superview, "and not on screen")
        XCTAssertTrue(Preloader.isHidden(hidden))
        XCTAssertEqual(commits, 0)
        XCTAssertEqual(Predict.stats["loaded.bar"], loadedBefore + 1)

        browser.navigate(url.absoluteString)
        XCTAssertTrue(tab.webView === hidden, "the tab shows the hidden web view")
        XCTAssertFalse(Preloader.isHidden(hidden))
        XCTAssertEqual(tab.url, url)
        XCTAssertEqual(tab.title, "Page")
        XCTAssertEqual(commits, 1, "the held-back commit hooks ran at adoption")
        XCTAssertEqual(Predict.stats["used.bar"], usedBefore + 1)
        XCTAssertTrue(hidden.uiDelegate === tab.webDelegate && hidden.navigationDelegate === tab.webDelegate)
        let onScreen = await TestBrowser.wait(timeout: 3) { self.shown(tab) }
        XCTAssertTrue(onScreen, "on screen")
        XCTAssertEqual(server.hits("/page"), 1, "never loaded twice")
        var recorded = false
        for _ in 0..<30 where !recorded {
            recorded = await withCheckedContinuation { done in
                HistoryStore.shared.list(query: url.absoluteString, limit: 5) { done.resume(returning: $0.contains { $0.url == url }) }
            }
            if !recorded { try await Task.sleep(for: .milliseconds(100)) }
        }
        XCTAssertTrue(recorded, "adoption records the visit")
    }

    /// Commit (Return) to page shown, a page whose server takes 250 ms, with and without the
    /// hidden page (the Mac: 12 ms vs 187 ms). Printed for docs/ios-preload.md.
    func testCommitToShownWithAndWithoutPreload() async throws {
        server.html("/slow", "<title>Slow</title><h1>Slow page</h1><p>\(String(repeating: "text ", count: 400))</p>", delay: 0.25)
        func measure(_ query: String, preload: Bool) async throws -> Double {
            let url = server.url("/slow?\(query)")
            let tab = store.open(nil, select: true)
            defer { TestBrowser.close(tab) }
            try await Task.sleep(for: .milliseconds(300))
            if preload {
                preloader.preloadPages([url], in: store, load: [true])
                let hiddenPage = await preloaded(url)
                XCTAssertNotNil(hiddenPage)
                try await Task.sleep(for: .milliseconds(150))
            }
            let start = CACurrentMediaTime()
            browser.navigate(url.absoluteString)
            let onScreen = await TestBrowser.wait(timeout: 30) { self.shown(tab) }
            XCTAssertTrue(onScreen, "\(query) shown")
            return (CACurrentMediaTime() - start) * 1000
        }
        var cold: [Double] = [], warm: [Double] = []
        for i in 0..<5 {
            cold.append(try await measure("cold\(i)", preload: false))
            warm.append(try await measure("warm\(i)", preload: true))
        }
        let median = { (values: [Double]) in values.sorted()[values.count / 2] }
        print("KITE_MEASURE commit-to-shown cold \(cold.map { Int($0) }) median \(Int(median(cold))) ms; preloaded \(warm.map { Int($0) }) median \(Int(median(warm))) ms")
        XCTAssertLessThan(median(warm), median(cold) / 2)
    }

    func testWrongGuessesGoOnTime() async throws {
        preloader.timings.commitGrace = 0.2
        preloader.timings.pageGrace = 0.3
        preloader.timings.laterGuesses = 0.02
        for path in ["/a", "/b", "/c"] { server.html(path, "<p>\(path)</p>") }
        let (a, b, c) = (server.url("/a"), server.url("/b"), server.url("/c"))
        _ = newTab()
        preloader.preloadPages([a, b], in: store, load: [true, true])
        let pageA = await preloaded(a)
        XCTAssertNotNil(pageA)
        let pageB = await preloaded(b)
        XCTAssertNotNil(pageB, "the second guess after the list held")
        browser.navigate(a.absoluteString)
        XCTAssertNotNil(preloader.pageForTesting(b), "a wrong guess gets its grace")
        let dropped = Date()
        let bGone = await TestBrowser.wait(timeout: 2) { self.preloader.pageForTesting(b) == nil }
        XCTAssertTrue(bGone)
        XCTAssertEqual(Date().timeIntervalSince(dropped), 0.2, accuracy: 0.15)
        XCTAssertEqual(preloader.lastDrop, .unused)

        _ = newTab()
        preloader.preloadPages([c], in: store, load: [true])
        let pageC = await preloaded(c)
        XCTAssertNotNil(pageC)
        preloader.typingEnded(in: store)
        let ended = Date()
        let cGone = await TestBrowser.wait(timeout: 2) { self.preloader.pageForTesting(c) == nil }
        XCTAssertTrue(cGone)
        XCTAssertEqual(Date().timeIntervalSince(ended), 0.3, accuracy: 0.15, "the bar closed: the page grace")

        preloader.timings.maxUnused = 0.3
        preloader.preloadPages([a], in: store, load: [true])
        let aGone = await TestBrowser.wait(timeout: 2) { self.preloader.pageForTesting(a) == nil }
        XCTAssertTrue(aGone, "never needed: gone")
    }

    func testNewGuessesReplaceOldOnes() async throws {
        for path in ["/a", "/b"] { server.html(path, "<p>\(path)</p>") }
        _ = newTab()
        preloader.preloadPages([server.url("/a")], in: store, load: [true])
        preloader.preloadPages([server.url("/b")], in: store, load: [true])
        XCTAssertNil(preloader.pageForTesting(server.url("/a")))
        XCTAssertEqual(preloader.lastDrop, .replaced)
        XCTAssertNotNil(preloader.pageForTesting(server.url("/b")))
    }

    // MARK: Hard rules

    func testOnlySafeURLs() {
        let safe = ["https://example.com/", "https://news.example/story/12", "https://shop.example/product?id=4", "http://127.0.0.1:8/x"]
        for url in safe { XCTAssertTrue(Preloader.isSafeToPreload(URL(string: url)!), url) }
        let unsafe = [
            "https://example.com/logout", "https://example.com/account/sign-out", "https://example.com/signOut",
            "https://example.com/?action=log+off", "https://example.com/user/deleteAccount", "https://mail.example/unsubscribe?id=1",
            "https://shop.example/checkout", "https://shop.example/cart/pay", "https://example.com/order/cancel",
            "http://never-visited.example/", "ftp://example.com/file", "file:///etc/hosts", "javascript:alert(1)", "data:text/html,x",
            // Session and account switches (the Mac's list): Netflix's profile switch, sign-in hand-overs.
            "https://www.netflix.com/SwitchProfile?tkn=AB12", "https://example.com/oauth/authorize?client_id=1",
            "https://example.com/auth/callback?code=9", "https://example.com/account/reset-password", "https://example.com/?token=x",
        ]
        for url in unsafe { XCTAssertFalse(Preloader.isSafeToPreload(URL(string: url)!), url) }
        XCTAssertTrue(Preloader.isSafeToPreload(URL(string: "https://example.com/signature/payload")!), "whole words only")
    }

    func testUnsafeGuessIsNeverRequested() async throws {
        server.html("/logout", "<p>bye</p>")
        _ = newTab()
        preloader.preloadPages([server.url("/logout")], in: store, load: [true])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(preloader.pageForTesting(server.url("/logout")))
        XCTAssertEqual(server.hits("/logout"), 0)
    }

    func testNeverForPrivateTabs() async throws {
        server.html("/a", "<p>a</p>")
        let tab = newTab(isPrivate: true)
        XCTAssertTrue(store.isPrivate)
        preloader.preloadPages([server.url("/a")], in: store, load: [true])
        XCTAssertNil(preloader.pageForTesting(server.url("/a")))
        XCTAssertFalse(Preloader.adopt(server.url("/a"), into: tab))
        XCTAssertEqual(server.hits("/a"), 0)
    }

    /// Anything a hidden page would show or start drops it.
    func testHiddenPageThatAsksForSomethingIsDropped() async throws {
        server.html("/alert", "<script>alert('hi')</script>")
        server.html("/ask", "<script>confirm('sure?')</script>")
        server.html("/open", "<script>window.open('/x')</script>")
        server.html("/mail", "<script>location.href = 'mailto:someone@example.com'</script>")
        server.route("/file", status: 200, headers: ["Content-Type": "application/octet-stream", "Content-Disposition": "attachment; filename=a.bin"],
                     body: "bytes")
        server.route("/redirect", status: 302, headers: ["Location": "/logout"])
        server.route("/auth", status: 401, headers: ["WWW-Authenticate": "Basic realm=\"x\""])
        let cases: [(String, Preloader.DropReason)] = [
            ("/alert", .dialog), ("/ask", .dialog), ("/open", .window), ("/mail", .externalApp),
            ("/file", .download), ("/redirect", .unsafe), ("/auth", .signIn),
        ]
        _ = newTab()
        for (path, reason) in cases {
            let url = server.url(path)
            preloader.preloadPages([url], in: store, load: [true])
            XCTAssertNotNil(preloader.pageForTesting(url), path)
            let dropped = await TestBrowser.wait(timeout: 20) { self.preloader.pageForTesting(url) == nil }
            XCTAssertTrue(dropped, "\(path) dropped (hits \(server.hits(path)), loading \(preloader.pageForTesting(url)?.host.webView?.isLoading == true))")
            XCTAssertEqual(preloader.lastDrop, reason, path)
        }
        XCTAssertEqual(server.hits("/logout"), 0, "the redirect to an unsafe URL never left")
        XCTAssertEqual(server.hits("/x"), 0, "no window opened")
    }

    /// A hidden page never sends a form: a page that submits itself (a sign-in hand-over, a
    /// consent step) is dropped before the request leaves (the Mac's rule, Chrome's
    /// `kFormSubmitWhenPrerendering`).
    func testHiddenPageThatSendsAFormIsDropped() async throws {
        server.html("/autopost", "<form method=post action=/sink><input name=a value=1></form><script>document.forms[0].submit()</script>")
        server.html("/autoget", "<form method=get action=/sink><input name=a value=1></form><script>document.forms[0].submit()</script>")
        server.html("/sink", "<p>sent</p>")
        _ = newTab()
        for path in ["/autopost", "/autoget"] {
            let url = server.url(path)
            preloader.preloadPages([url], in: store, load: [true])
            XCTAssertNotNil(preloader.pageForTesting(url), path)
            let dropped = await TestBrowser.wait(timeout: 20) { self.preloader.pageForTesting(url) == nil }
            XCTAssertTrue(dropped, "\(path) dropped")
            XCTAssertEqual(preloader.lastDrop, .unsafe, path)
        }
        XCTAssertEqual(server.hits("/sink"), 0, "no form left a hidden page")
    }

    func testMemoryWarningDropsEverythingForAMinute() async throws {
        server.html("/a", "<p>a</p>")
        _ = newTab()
        preloader.preloadPages([server.url("/a")], in: store, load: [true])
        XCTAssertNotNil(preloader.pageForTesting(server.url("/a")))
        TabLifecycle.shared.handleMemoryWarning()
        XCTAssertNil(preloader.pageForTesting(server.url("/a")))
        XCTAssertEqual(preloader.lastDrop, .memoryPressure)
        XCTAssertFalse(Predict.allowed, "nothing for 60 s")
        preloader.preloadPages([server.url("/a")], in: store, load: [true])
        XCTAssertNil(preloader.pageForTesting(server.url("/a")))
    }

    /// Low Power Mode, heat, Low Data Mode, the background: everything goes, nothing starts.
    func testConditionsThatStopPreloading() async throws {
        server.html("/a", "<p>a</p>")
        let url = server.url("/a")
        _ = newTab()
        let conditions: [(String, Predict.Conditions)] = [
            ("Low Power Mode", .init(lowPower: true, thermal: .nominal, background: false, network: (false, false))),
            ("thermal serious", .init(lowPower: false, thermal: .serious, background: false, network: (false, false))),
            ("thermal critical", .init(lowPower: false, thermal: .critical, background: false, network: (false, false))),
            ("background", .init(lowPower: false, thermal: .nominal, background: true, network: (false, false))),
            ("Low Data Mode", .init(lowPower: false, thermal: .nominal, background: false, network: (true, false))),
        ]
        for (name, condition) in conditions {
            Predict.conditionsForTesting = Self.allowedConditions
            preloader.preloadPages([url], in: store, load: [true])
            XCTAssertNotNil(preloader.pageForTesting(url), name)
            Predict.conditionsForTesting = condition
            XCTAssertNil(preloader.pageForTesting(url), "\(name): dropped")
            XCTAssertEqual(preloader.lastDrop, .disallowed, name)
            preloader.preloadPages([url], in: store, load: [true])
            XCTAssertNil(preloader.pageForTesting(url), "\(name): nothing starts")
        }
        Predict.conditionsForTesting = Self.allowedConditions
        XCTAssertTrue(Predict.allowed)
    }

    func testExpensiveNetworkLoadsOnlyTheFirstGuess() async throws {
        preloader.timings.laterGuesses = 0.02
        for path in ["/a", "/b"] { server.html(path, "<p>\(path)</p>") }
        _ = newTab()
        preloader.preloadPages([server.url("/a"), server.url("/b")], in: store, load: [true, true])
        let pageB = await preloaded(server.url("/b"))
        XCTAssertNotNil(pageB)
        Predict.conditionsForTesting = .init(lowPower: false, thermal: .nominal, background: false, network: (false, true))
        XCTAssertNotNil(preloader.pageForTesting(server.url("/a")), "the first guess stays")
        XCTAssertNil(preloader.pageForTesting(server.url("/b")), "the second goes")
        XCTAssertEqual(preloader.lastDrop, .expensive)
        preloader.dropAll()
        preloader.preloadPages([server.url("/a"), server.url("/b")], in: store, load: [true, true])
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNotNil(preloader.pageForTesting(server.url("/a")))
        XCTAssertNil(preloader.pageForTesting(server.url("/b")))
    }

    // MARK: Limits

    func testBudgetKeepsTheBetterGuesses() async throws {
        preloader.timings.budget = 2
        preloader.timings.laterGuesses = 0.02
        for path in ["/a", "/b", "/c"] { server.html(path, "<p>\(path)</p>") }
        _ = newTab()
        let urls = [server.url("/a"), server.url("/b"), server.url("/c")]
        preloader.preloadPages(urls, in: store, load: [true, true, true])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(preloader.pageForTesting(urls[0]))
        XCTAssertNotNil(preloader.pageForTesting(urls[1]))
        XCTAssertNil(preloader.pageForTesting(urls[2]), "the third guess never pushes out a better one")
        XCTAssertEqual(server.hits("/c"), 0)
        XCTAssertEqual(Preloader.Timings.memoryBudget, ProcessInfo.processInfo.physicalMemory >= 8 << 30 ? 3 : ProcessInfo.processInfo.physicalMemory >= 6 << 30 ? 2 : 1)
    }

    func testMemoryHeadroomIsChecked() async throws {
        server.html("/a", "<p>a</p>")
        _ = newTab()
        preloader.timings.minAvailableMemory = .max
        preloader.preloadPages([server.url("/a")], in: store, load: [true])
        // The simulator reports no limit (0): the check passes there; on a device it holds the load back.
        XCTAssertEqual(preloader.pageForTesting(server.url("/a")) == nil, os_proc_available_memory() > 0)
    }

    func testRateLimits() async throws {
        preloader.timings.rateLimit = 3
        preloader.timings.siteLimit = 2
        for path in ["/a", "/b", "/c", "/d"] { server.html(path, "<p>\(path)</p>") }
        _ = newTab()
        preloader.preloadPages([server.url("/a")], in: store, load: [true])
        preloader.preloadPages([server.url("/b")], in: store, load: [true])
        preloader.preloadPages([server.url("/c")], in: store, load: [true])
        XCTAssertNil(preloader.pageForTesting(server.url("/c")), "the site limit (2 a minute)")
        preloader.timings.siteLimit = 12
        preloader.preloadPages([server.url("/c")], in: store, load: [true])
        XCTAssertNotNil(preloader.pageForTesting(server.url("/c")))
        preloader.preloadPages([server.url("/d")], in: store, load: [true])
        XCTAssertNil(preloader.pageForTesting(server.url("/d")), "the overall limit (3 a minute)")
    }

    func testSearchResultsLimit() async throws {
        preloader.timings.searchLimit = 1
        server.html("/search", "<p>results</p>")
        _ = newTab()
        preloader.preloadPages([server.url("/search?q=one")], in: store, load: [true], searches: [true])
        XCTAssertNotNil(preloader.pageForTesting(server.url("/search?q=one")))
        preloader.preloadPages([server.url("/search?q=two")], in: store, load: [true], searches: [true])
        XCTAssertNil(preloader.pageForTesting(server.url("/search?q=two")), "one results page a minute here")
    }

    func testSameTarget() {
        let same = [("https://Example.com", "https://example.com/"), ("https://example.com:443/a", "https://example.com/a"),
                    ("http://example.com:80/", "http://example.com/")]
        for (a, b) in same { XCTAssertTrue(Preloader.sameTarget(URL(string: a)!, URL(string: b)!), "\(a) = \(b)") }
        let different = [("https://example.com/a", "https://example.com/a?x"), ("http://example.com/", "https://example.com/"),
                         ("https://example.com/a#x", "https://example.com/a")]
        for (a, b) in different { XCTAssertFalse(Preloader.sameTarget(URL(string: a)!, URL(string: b)!), "\(a) ≠ \(b)") }
    }
}
