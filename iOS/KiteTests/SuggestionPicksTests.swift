import XCTest
@testable import Kite

/// Address-field rows ordered by what the user picked before after the same typed prefix
/// (`SuggestionPicks`, the Mac's `SuggestionRanking` pick lookup), the picked page as Top Hit
/// with its full address, and the bookmark search's cached index.
@MainActor
final class SuggestionPicksTests: XCTestCase {
    typealias Candidate = SuggestionEngine.Candidate
    private let now = Date()

    private func url(_ text: String) -> URL { URL(string: text)! }

    /// Statistics where `picks` times the user typed `typed` (each of its prefixes, as the
    /// predictor records them) and opened `opened`.
    private func makeStats(_ picks: [(typed: String, opened: String, times: Int)], tab: Bool = false, daysAgo: Double = 0) -> SearchPredictorStats {
        var stats = SearchPredictorStats(salt: 0x5EED)
        let time = SearchTime(now.addingTimeInterval(-daysAgo * 86_400))
        for pick in picks {
            let prefixes = (1...pick.typed.count).map { String(pick.typed.prefix($0).prefix(8)) }
            let key = (tab ? "t:" : "") + SearchFeatures.urlKey(url(pick.opened))
            for _ in 0..<pick.times { stats.recordPick(key, prefixes: Array(Set(prefixes)), time: time) }
        }
        return stats
    }

    private func history(_ address: String, _ title: String, visits: Int = 1, picks: Float = 0) -> Candidate {
        Candidate(source: .history, title: title, url: url(address), visits: visits, lastVisit: now, picks: picks)
    }

    // MARK: Lookup

    func testGateKeysAndDecay() throws {
        let stats = makeStats([("kite", "https://www.kite.example/docs/", 3)])
        XCTAssertNil(SuggestionPicks(typed: "zz", stats: stats, now: now), "nothing picked after this prefix: no lookup per row")
        XCTAssertNil(SuggestionPicks(typed: "ki", stats: nil, now: now))
        XCTAssertNil(SuggestionPicks(typed: "  ", stats: stats, now: now))
        let picks = try XCTUnwrap(SuggestionPicks(typed: " KI ", stats: stats, now: now), "trimmed and lowercased like the predictor")
        XCTAssertEqual(picks.prefix, "ki")
        XCTAssertEqual(picks.picks(url("https://kite.example/docs")), 3, accuracy: 0.01, "the same page however the URL is written")
        XCTAssertEqual(picks.picks(url("https://kite.example/")), 0)
        XCTAssertEqual(picks.picks(url("https://kite.example/docs"), tab: true), 0, "a page pick is not a Switch to Tab pick")
        // Longer texts share the first 8 characters.
        let long = makeStats([("kitesurfing", "https://surf.example/", 1)])
        XCTAssertEqual(try XCTUnwrap(SuggestionPicks(typed: "kitesurfer", stats: long, now: now)).picks(url("https://surf.example/")), 1, accuracy: 0.01)
        // 30-day half-life; below 0.3 decayed picks nothing moves.
        let old = makeStats([("ki", "https://kite.example/", 1)], daysAgo: 30)
        XCTAssertEqual(try XCTUnwrap(SuggestionPicks(typed: "ki", stats: old, now: now)).picks(url("https://kite.example/")), 0.5, accuracy: 0.01)
        XCTAssertNil(SuggestionPicks(typed: "ki", stats: makeStats([("ki", "https://kite.example/", 1)], daysAgo: 60), now: now))
        // Switch to Tab picks rank the tab row.
        let tabs = makeStats([("ki", "https://kite.example/", 2)], tab: true)
        let tabPicks = try XCTUnwrap(SuggestionPicks(typed: "ki", stats: tabs, now: now))
        var candidates = [Candidate(source: .openTab, title: "Kite", url: url("https://kite.example/"), tabID: UUID()),
                          Candidate(source: .history, title: "Kite", url: url("https://kite.example/"))]
        tabPicks.apply(&candidates)
        XCTAssertEqual(candidates.map(\.picks), [2, 0])
    }

    // MARK: Order

    func testPickedRowsGoFirstWithinTheirKind() {
        let candidates = [
            history("https://kite.example/often", "Kite often", visits: 40),
            history("https://kite.example/picked", "Kite picked", visits: 1, picks: 1.2),
            history("https://kite.example/once", "Kite once", visits: 3, picks: 0.5),
            Candidate(source: .bookmark, title: "Kite mark", url: url("https://kite.example/mark")),
        ]
        let rows = SuggestionEngine.assemble("kite", candidates: candidates, remote: [], now: now)
        XCTAssertEqual(rows.first?.url?.absoluteString, "https://kite.example/", "below `inlinePicks` the Top Hit stays the site")
        let local = rows.filter { $0.kind == .history || $0.kind == .bookmark }.map { $0.url!.path }
        XCTAssertEqual(local, ["/mark", "/picked", "/once", "/often"], "kinds keep Safari's order; picks first inside one")
        // Without picks: the old order (score).
        let plain = candidates.map { var c = $0; c.picks = 0; return c }
        let before = SuggestionEngine.assemble("kite", candidates: plain, remote: [], now: now)
            .filter { $0.kind == .history }.map { $0.url!.path }
        XCTAssertEqual(before.first, "/often")
    }

    func testTopHitIsThePickedPageWithItsFullAddress() throws {
        var candidates = [
            history("https://www.apple.com/iphone/", "iPhone - Apple", visits: 2),
            history("https://www.apple.com/", "Apple", visits: 9),
        ]
        // Not picked often enough: the site, as before.
        candidates[0].picks = 1
        var top = try XCTUnwrap(SuggestionEngine.topHit("app", candidates: candidates, now: now))
        XCTAssertEqual(top.url?.absoluteString, "https://www.apple.com/")
        XCTAssertLessThan(top.picks, SuggestionPicks.inlinePicks)
        candidates[0].picks = 2
        top = try XCTUnwrap(SuggestionEngine.topHit("app", candidates: candidates, now: now))
        XCTAssertEqual(top.url?.absoluteString, "https://www.apple.com/iphone/")
        XCTAssertEqual(top.title, "iPhone - Apple")
        XCTAssertEqual(top.picks, 2)
        // The phone's inline completion: the whole address for a picked page, the host otherwise.
        XCTAssertEqual(PhoneAddressPill.completion(for: "app", url: top.url!, page: true), "le.com/iphone")
        XCTAssertEqual(PhoneAddressPill.completion(for: "app", url: top.url!), "le.com")
        XCTAssertEqual(PhoneAddressPill.completion(for: "news", url: url("https://news.example/item?id=7"), page: true), ".example/item?id=7")
        // A picked page whose address doesn't start with the text: a frequent-enough title hit.
        let titled = [history("https://mail.example/u/0/", "Inbox - Mail", visits: 1, picks: 2)]
        XCTAssertEqual(SuggestionEngine.topHit("inbox", candidates: titled, now: now)?.url, titled[0].url)
        // Open tabs' (Switch to Tab) picks never make the Top Hit a page load.
        let tab = Candidate(source: .openTab, title: "iPhone", url: url("https://www.apple.com/iphone/"), lastVisit: now,
                            tabID: UUID(), picks: 5)
        top = try XCTUnwrap(SuggestionEngine.topHit("app", candidates: [tab, history("https://www.apple.com/", "Apple", visits: 9)], now: now))
        XCTAssertEqual(top.url?.absoluteString, "https://www.apple.com/")
    }

    // MARK: Engine

    func testQueryRanksHistoryOffTheMainThread() {
        let engine = SuggestionEngine()
        engine.session = StubURLProtocol.session()
        engine.remoteEnabled = { false }
        engine.engine = { .duckDuckGo }
        engine.savedItems = { _ in [] }
        let picked = url("https://kite.example/picked")
        engine.pickStats = { _ in self.makeStats([("kite", "https://kite.example/picked", 3)]) }
        var rankedOnMain: Bool?
        engine.historySearch = { _, _, done in
            DispatchQueue.global().async {
                done([HistoryStore.Entry(url: URL(string: "https://kite.example/often")!, title: "Kite often", visits: 50, lastVisit: Date()),
                      HistoryStore.Entry(url: picked, title: "Kite picked", visits: 1, lastVisit: Date())])
            }
        }
        let store = TabStore(sceneIdentifier: "test-\(UUID())")
        let done = expectation(description: "history")
        var last: [Suggestion] = []
        engine.query("kite", store: store) { rows in
            last = rows
            if rows.contains(where: { $0.kind == .history }) { rankedOnMain = Thread.isMainThread; done.fulfill() }
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(rankedOnMain, true, "results arrive on the main thread")
        XCTAssertEqual(last.first?.kind, .topHit)
        XCTAssertEqual(last.first?.url, picked, "picked 3 times: the page itself")
        XCTAssertEqual(last.filter { $0.kind == .history }.first?.url?.path, "/often", "the Top Hit's page isn't repeated")

        // A private window gets no statistics (the live lookup), so nothing is reordered.
        let live = SuggestionEngine()
        let privateStore = TabStore(sceneIdentifier: "test-\(UUID())")
        _ = privateStore.open(nil, isPrivate: true, select: true)
        XCTAssertTrue(privateStore.isPrivate)
        XCTAssertNil(live.pickStats(privateStore))
    }

    /// Per keystroke the main thread does one hash when nothing was picked after the prefix.
    func testLookupCostPerKeystroke() throws {
        var stats = SearchPredictorStats(salt: 1)
        let time = SearchTime(now)
        for i in 0..<3_000 { stats.recordPick("u:https://site\(i).example", prefixes: ["s", "si", "sit"], time: time) }
        let candidates = (0..<35).map { history("https://site\($0).example/page", "Site \($0)") }
        let rounds = 200
        var start = Date()
        for _ in 0..<rounds { _ = SuggestionPicks(typed: "zq", stats: stats, now: now) }
        let gate = Date().timeIntervalSince(start) / Double(rounds)
        let picks = try XCTUnwrap(SuggestionPicks(typed: "sit", stats: stats, now: now))
        start = Date()
        for _ in 0..<rounds { var copy = candidates; picks.apply(&copy) }
        let full = Date().timeIntervalSince(start) / Double(rounds)
        print("KITE-MEASURE picks: gate \(Int(gate * 1e6)) µs, 35 rows \(Int(full * 1e6)) µs (debug, Simulator)")
        XCTAssertLessThan(gate, 0.001)
        XCTAssertLessThan(full, 0.005)
    }

    // MARK: Bookmarks

    func testBookmarkSearchUsesTheCachedIndexAndSeesChanges() throws {
        let store = BookmarkStore(file: nil)
        for i in 0..<1_000 { _ = store.add(url: url("https://www.site\(i).example/path/\(i)?q=\(i)"), title: "Bookmark \(i)") }
        XCTAssertEqual(store.search("site42.example/path", limit: 20).count, 1)
        XCTAssertEqual(store.search("BOOKMARK 99", limit: 20).map(\.title).sorted(), ["Bookmark 99", "Bookmark 990", "Bookmark 991", "Bookmark 992",
            "Bookmark 993", "Bookmark 994", "Bookmark 995", "Bookmark 996", "Bookmark 997", "Bookmark 998", "Bookmark 999"])
        XCTAssertTrue(store.search("www.", limit: 20).isEmpty, "the displayed address, without www.")
        let rounds = 50
        var start = Date()
        for i in 0..<rounds { _ = store.search("kite\(i)", limit: 20) }
        let indexed = Date().timeIntervalSince(start) / Double(rounds)
        // What each keystroke cost before: every bookmark's URL parsed and lowercased again.
        start = Date()
        for i in 0..<rounds {
            let needle = "kite\(i)"
            _ = store.all().filter { $0.title.lowercased().contains(needle) || ($0.url.map { URLText.display($0).lowercased().contains(needle) } ?? false) }
        }
        let before = Date().timeIntervalSince(start) / Double(rounds)
        print("KITE-MEASURE bookmark search, 1,000 bookmarks, per keystroke: \(Int(indexed * 1e6)) µs vs \(Int(before * 1e6)) µs before (debug, Simulator)")
        // Changes are seen at once.
        let node = try XCTUnwrap(store.add(url: url("https://kites.example/"), title: "Kite Festival"))
        XCTAssertEqual(store.search("festival").first?.id, node.id)
        store.update(node, title: "Wind Day", url: url("https://wind.example/"))
        XCTAssertTrue(store.search("festival").isEmpty)
        XCTAssertEqual(store.search("wind.example").first?.id, node.id)
        store.remove(node)
        XCTAssertTrue(store.search("wind").isEmpty)
    }
}
