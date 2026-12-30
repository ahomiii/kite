import UIKit
import WebKit
import XCTest
@testable import Kite

/// Preloading end to end on a realistic script (docs/ios-performance.md, round 3): 20
/// navigations against a loopback "news site" (127.0.0.1, links without a query) and a "forum"
/// (localhost, every thread and user link has a query, as on Hacker News), typed in the real
/// address field and tapped as a finger does (the press ~100 ms before the tap, after reading
/// the page for a moment). Prints, per navigation, whether the page shown was a hidden one and
/// the time from Return or the tap to the page on screen; then the same script in Efficiency,
/// where the server must see exactly the navigations and nothing else.
///
/// Typed searches are decided and counted but never requested (a real engine's results page):
/// a search counts as a hit when its results page was being loaded hidden at Return.
@MainActor
final class PreloadScriptTests: PredictTestCase {
    private var port: UInt16 { server.port }
    private var news: String { "127.0.0.1:\(port)" }
    private var forum: String { "localhost:\(port)" }
    private var savedSuggestions = true

    override func setUp() async throws {
        try await super.setUp()
        savedSuggestions = Preferences.shared.searchSuggestions
        Preferences.shared.searchSuggestions = false   // no request to a real engine's suggestions
        preloader.allowHTTPForTesting("localhost")
        Preloader.skipLoadForTesting = { url in !["127.0.0.1", "localhost"].contains(url.host ?? "") }
        let words = String(repeating: "The council met on Tuesday and talked about the river, the bridge and the budget. ", count: 12)
        let card = { (n: Int) in
            "<a class=\"card\" href=\"/news/s\(n)\"><h2>Story \(n): a long headline about something that happened in town today</h2><p>\(words.prefix(90))</p></a>"
        }
        server.html("/news", """
        <meta name="viewport" content="width=device-width"><title>News</title>
        <style>body { margin: 0; font: 16px -apple-system } nav a { margin: 6px } .card { display: block; height: 230px; margin: 12px; padding: 8px; background: #eee; color: #000; text-decoration: none }</style>
        <header><nav><a href="/news">Front</a><a href="/news/world">World</a><a href="/news/login">Sign in</a></nav></header>
        <main>\((1...6).map(card).joined())<a rel="next" href="/news?p=2">More stories</a></main>
        """, delay: 0.15)
        server.html("/news/world", """
        <meta name="viewport" content="width=device-width"><title>World</title>
        <style>body { margin: 0; font: 16px -apple-system } .card { display: block; height: 230px; margin: 12px; padding: 8px; background: #eee; color: #000; text-decoration: none }</style>
        <main>\([1, 5, 6].map(card).joined())</main>
        """, delay: 0.15)
        for n in 1...6 {
            server.html("/news/s\(n)", """
            <meta name="viewport" content="width=device-width"><title>Story \(n)</title>
            <style>body { margin: 0 16px; font: 17px -apple-system }</style>
            <h1>Story \(n): a long headline about something that happened in town today</h1>
            <p>\(words) Read the <a id="related" href="/news/s\(n % 6 + 1)">related story about the bridge</a> too.
            <a id="comments" href="/news/comments?story=\(n)">42 comments</a>.
            Discussed on <a id="forum" href="http://\(forum)/forum">the forum</a>.</p><p>\(words)</p>
            """, delay: 0.15)
        }
        server.html("/news/comments", "<meta name=\"viewport\" content=\"width=device-width\"><title>Comments</title><p>\(words)</p>", delay: 0.15)
        let threads = (1...12).map { "<li><a href=\"/forum/item?id=\($0)\">Thread \($0): somebody asks a long question about bridges</a> <a href=\"/forum/user?id=u\($0)\">u\($0)</a></li>" }
        server.html("/forum", """
        <meta name="viewport" content="width=device-width"><title>Forum</title>
        <style>body { margin: 8px; font: 15px -apple-system } li { margin: 10px 0 }</style><ol>\(threads.joined())</ol>
        """, delay: 0.15)
        server.html("/forum/item", """
        <meta name="viewport" content="width=device-width"><title>Thread</title>
        <style>body { margin: 8px; font: 15px -apple-system }</style><h3>A thread</h3><p>\(words)</p>
        <p>by <a id="user" href="/forum/user?id=bob">bob</a> · <a id="nextThread" href="/forum/item?id=2">next thread</a></p>
        """, delay: 0.15)
        server.html("/forum/user", "<meta name=\"viewport\" content=\"width=device-width\"><title>User</title><p>bob</p>", delay: 0.15)
        // The sites the script types were visited before (the typing rule wants 3 visits).
        for path in ["http://\(news)/news", "http://\(forum)/forum"] {
            for day in 1...4 { HistoryStore.shared.recordVisit(url: URL(string: path)!, title: "", date: Date().addingTimeInterval(-Double(day) * 3600)) }
        }
        HistoryStore.shared.flush()
    }

    override func tearDown() async throws {
        Preloader.skipLoadForTesting = nil
        Preferences.shared.searchSuggestions = savedSuggestions
        try await super.tearDown()
    }

    // MARK: Steps

    struct Step {
        var kind: String       // "typed", "search", "link"
        var what: String
        var hit: Bool
        var ms: Double
        var note: String = ""
    }

    private func focusedField(in view: UIView) -> UITextField? {
        if let field = view as? UITextField, field.isFirstResponder { return field }
        for subview in view.subviews { if let found = focusedField(in: subview) { return found } }
        return nil
    }

    /// Types `text` in the address field a character at a time (120 ms apart), then Return
    /// (or, for a search, closes the field: the results page is never requested).
    private func type(_ text: String, in tab: Tab, search: Bool = false) async throws -> Step {
        browser.chrome?.focusAddressBar()
        try await Task.sleep(for: .milliseconds(300))
        let field = try XCTUnwrap(focusedField(in: browser.view), "the address field is focused")
        for end in text.indices.dropFirst() + [text.endIndex] {
            field.text = String(text[..<end])
            field.sendActions(for: .editingChanged)
            try await Task.sleep(for: .milliseconds(120))
        }
        try await Task.sleep(for: .milliseconds(200))
        if search {
            let target = Preferences.shared.searchEngine.searchURL(for: text)
            let hit = preloader.pageForTesting(target) != nil
            field.resignFirstResponder()
            try await Task.sleep(for: .milliseconds(300))
            return Step(kind: "search", what: text, hit: hit, ms: -1)
        }
        let expected = AddressInput.url(for: text)
        let hidden = expected.flatMap { preloader.pageForTesting($0)?.host.webView }
        let start = CACurrentMediaTime()
        _ = field.delegate?.textFieldShouldReturn?(field)
        let ok = await TestBrowser.wait(timeout: 20) { self.shown(tab) && tab.url?.path == expected?.path && tab.webView?.isLoading == false }
        XCTAssertTrue(ok, "\(text) shown")
        return Step(kind: "typed", what: text, hit: hidden != nil && tab.webView === hidden, ms: (CACurrentMediaTime() - start) * 1000)
    }

    /// Reads the page for `dwell` s, then taps the link `selector`: the press 100 ms before the
    /// click, as `LinkPreload`'s pointerdown does.
    private func tap(_ selector: String, in tab: Tab, dwell: Double = 1.5, scrollTo: Int? = nil) async throws -> Step {
        if let scrollTo { _ = await TestBrowser.js(tab, "window.scrollTo(0, \(scrollTo)); return 1") }
        try await Task.sleep(for: .seconds(dwell))
        let href = await TestBrowser.js(tab, "const a = document.querySelector('\(selector)'); return a ? a.href : ''")
        let url = try XCTUnwrap(URL(string: href), selector)
        let webView = try XCTUnwrap(tab.webView)
        let before = preloader.pageForTesting(url)?.kind
        preloader.pressLink(url, in: webView, of: tab)
        try await Task.sleep(for: .milliseconds(100))
        let hidden = preloader.pageForTesting(url)?.host.webView
        let wasFinished = preloader.pageForTesting(url)?.finished == true
        let start = CACurrentMediaTime()
        _ = await TestBrowser.js(tab, "document.querySelector('\(selector)').click(); return 1")
        let ok = await TestBrowser.wait(timeout: 20) {
            self.shown(tab) && tab.url?.absoluteString == url.absoluteString && tab.webView?.isLoading == false
        }
        XCTAssertTrue(ok, "\(href) shown")
        let hit = hidden != nil && tab.webView === hidden
        let why = hit ? (before.map { "\($0)" } ?? "press") + (wasFinished ? ", loaded" : ", loading")
            : !Preloader.linkLoads(url, kind: .press, from: webView.url) ? "rule: connection only"
            : hidden != nil ? "allowed, hidden page not used" : "allowed, none started"
        return Step(kind: "link", what: url.path + (url.query.map { "?" + $0 } ?? ""), hit: hit, ms: (CACurrentMediaTime() - start) * 1000, note: why)
    }

    /// The script: 5 typed addresses, 2 typed searches, 13 tapped links.
    private func runScript() async throws -> [Step] {
        let tab = newTab()
        try await Task.sleep(for: .milliseconds(500))
        var steps: [Step] = []
        steps.append(try await type("\(news)/news", in: tab))                           // 1
        steps.append(try await tap("a[href=\"/news/s1\"]", in: tab))                    // 2 the top story
        steps.append(try await tap("#related", in: tab))                                 // 3 an inline link, same site
        steps.append(try await tap("#comments", in: tab))                                // 4 same site, with a query
        steps.append(try await type("\(news)/news", in: tab))                           // 5
        steps.append(try await tap("a[href=\"/news/s3\"]", in: tab, scrollTo: 300))     // 6 a story further down
        steps.append(try await tap("#related", in: tab))                                 // 7
        steps.append(try await type("\(forum)/forum", in: tab))                         // 8
        steps.append(try await tap("a[href=\"/forum/item?id=1\"]", in: tab))            // 9 a thread (query)
        steps.append(try await tap("#user", in: tab))                                    // 10 a user (query)
        _ = await TestBrowser.js(tab, "history.back(); return 1")
        _ = await TestBrowser.wait(timeout: 10) { tab.webView?.url?.path == "/forum/item" && tab.webView?.isLoading == false }
        steps.append(try await tap("#nextThread", in: tab))                              // 11 the next thread (query)
        steps.append(try await type("bridge budget vote", in: tab, search: true))        // 12
        steps.append(try await type("kite browser speed", in: tab, search: true))        // 13
        steps.append(try await type("\(news)/news", in: tab))                           // 14
        steps.append(try await tap("a[href=\"/news/s5\"]", in: tab, scrollTo: 800))     // 15 after scrolling
        steps.append(try await tap("#related", in: tab))                                 // 16
        steps.append(try await tap("#forum", in: tab))                                   // 17 another site, no query
        steps.append(try await tap("a[href=\"/forum/item?id=3\"]", in: tab))            // 18
        steps.append(try await type("\(news)/news/world", in: tab))                     // 19 never visited
        steps.append(try await tap("a[href=\"/news/s1\"]", in: tab))                    // 20
        return steps
    }

    private func report(_ label: String, _ steps: [Step]) {
        for (index, step) in steps.enumerated() {
            print(String(format: "KITE_SCRIPT %@ %2d %-6@ %@ %7.0f ms  %@  %@", label, index + 1, step.kind, step.hit ? "HIT " : "miss",
                         step.ms, step.what, step.note))
        }
        for kind in ["typed", "search", "link"] {
            let rows = steps.filter { $0.kind == kind }
            let hits = rows.filter(\.hit)
            let median = { (values: [Double]) -> Int in values.isEmpty ? -1 : Int(values.sorted()[values.count / 2]) }
            print("KITE_SCRIPT \(label) \(kind): \(hits.count) of \(rows.count) shown preloaded; median ms preloaded \(median(hits.map(\.ms).filter { $0 >= 0 })), cold \(median(rows.filter { !$0.hit }.map(\.ms).filter { $0 >= 0 }))")
        }
    }

    func testRealisticScriptHitRateAndEfficiencyLoadsNothing() async throws {
        // Three runs of a 20-step script with reading pauses: over the default allowance.
        executionTimeAllowance = 360
        var hitsBefore = server.hits.count
        let performance = try await runScript()
        report("performance", performance)
        print("KITE_SCRIPT performance: \(server.hits.count - hitsBefore) requests to the server for \(performance.filter { $0.kind != "search" }.count) pages opened")
        XCTAssertGreaterThan(performance.filter(\.hit).count, 0, "preloading shows some pages from hidden ones")

        // What the rate limits (60 a minute, 12 a site) cost on this script: the same with them lifted.
        Preloader.instance?.resetForTesting()
        let saved = preloader.timings
        preloader.timings.rateLimit = 1000
        preloader.timings.siteLimit = 1000
        hitsBefore = server.hits.count
        let unlimited = try await runScript()
        report("nolimits", unlimited)
        print("KITE_SCRIPT nolimits: \(server.hits.count - hitsBefore) requests to the server for \(unlimited.filter { $0.kind != "search" }.count) pages opened")
        preloader.timings = saved

        // Efficiency (the default): the same script, and the server sees only what was opened.
        Preloader.instance?.resetForTesting()
        Preferences.shared.performanceMode = .efficiency
        try await Task.sleep(for: .milliseconds(500))
        hitsBefore = server.hits.count
        let efficiency = try await runScript()
        report("efficiency", efficiency)
        let requested = server.hits.count - hitsBefore
        let opened = efficiency.filter { $0.kind != "search" }.count
        print("KITE_SCRIPT efficiency: \(requested) requests to the server for \(opened) pages opened (+1 back); hidden pages \(Preloader.instance?.pages.count ?? 0)")
        XCTAssertEqual(efficiency.filter(\.hit).count, 0)
        XCTAssertEqual(Preloader.instance?.pages.count ?? 0, 0)
        XCTAssertLessThanOrEqual(requested, opened + 1, "no request but the pages opened (and the one Back reload)")
    }
}
