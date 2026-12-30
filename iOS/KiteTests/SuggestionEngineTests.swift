import XCTest
@testable import Kite

@MainActor
final class SuggestionEngineTests: XCTestCase {
    typealias Candidate = SuggestionEngine.Candidate
    private let now = Date()

    private func history(_ url: String, _ title: String, visits: Int = 1, daysAgo: Double = 0) -> Candidate {
        Candidate(source: .history, title: title, url: URL(string: url)!, visits: visits, lastVisit: now.addingTimeInterval(-daysAgo * 86400))
    }

    func testAddressPrefixAndMatchKinds() {
        XCTAssertEqual(SuggestionEngine.addressPrefix("https://www.Apple.com/iph"), "apple.com/iph")
        let apple = history("https://www.apple.com/iphone/", "iPhone - Apple")
        XCTAssertEqual(SuggestionEngine.match("app", apple), .address)
        XCTAssertEqual(SuggestionEngine.match("www.apple.com/iph", apple), .address)
        XCTAssertEqual(SuggestionEngine.match("iph", apple), .titleWord)
        XCTAssertEqual(SuggestionEngine.match("hone", apple), .contains)
        XCTAssertEqual(SuggestionEngine.match("zzz", apple), .none)
    }

    func testTopHitCompletesToTheSiteNotItsDeepestPage() throws {
        let candidates = [
            history("https://www.apple.com/iphone/", "iPhone - Apple", visits: 9),
            history("https://www.apple.com/", "Apple", visits: 2),
            history("https://apps.example/", "Apps", visits: 1, daysAgo: 40),
        ]
        let top = try XCTUnwrap(SuggestionEngine.topHit("app", candidates: candidates, now: now))
        XCTAssertEqual(top.kind, .topHit)
        XCTAssertEqual(top.url?.absoluteString, "https://www.apple.com/")
        XCTAssertEqual(top.title, "Apple")
        XCTAssertEqual(SuggestionEngine.inlineCompletion(typed: "app", url: top.url!), "le.com")
        XCTAssertEqual(SuggestionEngine.inlineCompletion(typed: "APP", url: top.url!), "le.com")
        // With a path typed, the page itself.
        let page = try XCTUnwrap(SuggestionEngine.topHit("apple.com/iph", candidates: candidates, now: now))
        XCTAssertEqual(page.url?.absoluteString, "https://www.apple.com/iphone/")
        XCTAssertEqual(SuggestionEngine.inlineCompletion(typed: "apple.com/iph", url: page.url!), "one")
    }

    func testTopHitSiteRootWithoutVisitsToIt() throws {
        let top = try XCTUnwrap(SuggestionEngine.topHit("git", candidates: [history("https://github.com/WebKit/WebKit", "WebKit")], now: now))
        XCTAssertEqual(top.url?.absoluteString, "https://github.com/")
        XCTAssertEqual(top.title, "github.com")
    }

    func testTitleTopHitNeedsFrequentVisits() {
        let rare = history("https://docs.example/swift", "Swift Guide", visits: 1, daysAgo: 20)
        XCTAssertNil(SuggestionEngine.topHit("swift", candidates: [rare], now: now))
        let frequent = history("https://docs.example/swift", "Swift Guide", visits: 8)
        XCTAssertEqual(SuggestionEngine.topHit("swift", candidates: [frequent], now: now)?.url, frequent.url)
    }

    func testAssembleOrderDedupAndCaps() {
        let tabID = UUID()
        let candidates = [
            Candidate(source: .openTab, title: "Kite docs", url: URL(string: "https://kite.example/docs")!, lastVisit: now, tabID: tabID),
            Candidate(source: .bookmark, title: "Kite home", url: URL(string: "https://kite.example/")!),
            history("https://kite.example/docs", "Kite docs", visits: 3),            // open in a tab: not repeated
            history("https://kite.example/blog", "Kite blog", visits: 2),
            history("https://kite.example/a", "a"), history("https://kite.example/b", "b"),
            history("https://kite.example/c", "c"), history("https://kite.example/d", "d"),
            Candidate(source: .readingList, title: "Kites of the world", url: URL(string: "https://read.example/kites")!, lastVisit: now),
        ]
        let result = SuggestionEngine.assemble("kite", candidates: candidates, remote: ["kite surfing", "KITE", "kite runner"], now: now)
        XCTAssertEqual(result.first?.kind, .topHit)
        XCTAssertEqual(result.first?.url?.absoluteString, "https://kite.example/")
        XCTAssertEqual(result[1], Suggestion(kind: .search, title: "kite", query: "kite"))
        XCTAssertEqual(result.filter { $0.kind == .search }.map(\.title), ["kite", "kite surfing", "kite runner"])
        let kinds = result.map(\.kind)
        XCTAssertEqual(kinds.firstIndex(of: .openTab).map { $0 < kinds.firstIndex(of: .history)! }, true)
        XCTAssertEqual(result.first { $0.kind == .openTab }?.tabID, tabID)
        XCTAssertLessThanOrEqual(result.filter { $0.kind == .history }.count, 4)
        let urls = result.compactMap(\.url).map(BookmarkStore.key)
        XCTAssertEqual(urls.count, Set(urls).count, "no URL twice")
        XCTAssertTrue(result.contains { $0.kind == .readingList })
    }

    func testParsesEngineFormats() {
        XCTAssertEqual(SuggestionEngine.parseRemote(Data(#"["kite",["kite surf","kite fest"]]"#.utf8)), ["kite surf", "kite fest"])
        XCTAssertEqual(SuggestionEngine.parseRemote(Data(#"[{"phrase":"a"},{"phrase":"b"}]"#.utf8)), ["a", "b"])
        XCTAssertEqual(SuggestionEngine.parseRemote(Data(#"["q",[{"phrase":"x"}]]"#.utf8)), ["x"])
        XCTAssertEqual(SuggestionEngine.parseRemote(Data("garbage".utf8)), [])
    }

    func testNoRemoteForAddresses() {
        XCTAssertFalse(SuggestionEngine.wantsRemote("https://x"))
        XCTAssertFalse(SuggestionEngine.wantsRemote("apple.com/iphone"))
        XCTAssertTrue(SuggestionEngine.wantsRemote("apple.com"))
        XCTAssertTrue(SuggestionEngine.wantsRemote("best kites 2026"))
    }

    // MARK: Engine (stages, debounce, cancellation)

    private func makeEngine(remote: Bool = true) -> SuggestionEngine {
        let engine = SuggestionEngine()
        engine.session = StubURLProtocol.session()
        engine.debounce = 0.05
        engine.remoteEnabled = { remote }
        engine.engine = { .duckDuckGo }
        engine.savedItems = { text in
            text.hasPrefix("ki") ? [Candidate(source: .bookmark, title: "Kite", url: URL(string: "https://kite.example/")!)] : []
        }
        engine.historySearch = { text, _, done in
            DispatchQueue.global().async {
                done(text.hasPrefix("ki") ? [HistoryStore.Entry(url: URL(string: "https://kite.example/blog")!, title: "Kite blog",
                                                                 visits: 2, lastVisit: Date())] : [])
            }
        }
        return engine
    }

    func testStagesLocalThenHistoryThenRemote() {
        StubURLProtocol.reset()
        StubURLProtocol.set("https://duckduckgo.com/ac/?type=list&q=kite", data: Data(#"["kite",["kite festival"]]"#.utf8))
        let engine = makeEngine()
        var updates: [[Suggestion]] = []
        let done = expectation(description: "remote")
        var predictions: [[Suggestion]] = []
        engine.query("kite", store: nil, ranked: { predictions.append($0) }) { suggestions in
            updates.append(suggestions)
            if suggestions.contains(where: { $0.title == "kite festival" }) { done.fulfill() }
        }
        XCTAssertEqual(updates.count, 1, "local results at once")
        XCTAssertTrue(predictions.isEmpty, "provisional rows must not replace a preload")
        XCTAssertEqual(updates[0].first?.kind, .topHit)
        wait(for: [done], timeout: 5)
        XCTAssertTrue(updates.last!.contains { $0.kind == .history && $0.title == "Kite blog" })
        XCTAssertGreaterThanOrEqual(updates.count, 3)
        XCTAssertFalse(predictions.isEmpty)
        XCTAssertTrue(predictions.allSatisfy { rows in rows.contains { $0.kind == .history && $0.title == "Kite blog" } })
    }

    func testNewerQueryDropsOlderResultsAndRespectsSetting() {
        StubURLProtocol.reset()
        StubURLProtocol.set("https://duckduckgo.com/ac/?type=list&q=ki", data: Data(#"["ki",["ki old"]]"#.utf8))
        StubURLProtocol.set("https://duckduckgo.com/ac/?type=list&q=kit", data: Data(#"["kit",["kit new"]]"#.utf8))
        let engine = makeEngine()
        var stale = 0
        engine.query("ki", store: nil) { _ in stale += 1 }
        let staleBefore = stale
        let done = expectation(description: "new")
        engine.query("kit", store: nil) { suggestions in
            if suggestions.contains(where: { $0.title == "kit new" }) { done.fulfill() }
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(stale, staleBefore, "the older query never completes again")
        XCTAssertFalse(StubURLProtocol.requested.contains { $0.absoluteString.hasSuffix("q=ki") }, "debounced away")

        StubURLProtocol.reset()
        let quiet = makeEngine(remote: false)
        let finished = expectation(description: "local")
        quiet.query("kite", store: nil) { suggestions in
            if suggestions.contains(where: { $0.kind == .history }) { finished.fulfill() }
        }
        wait(for: [finished], timeout: 5)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(StubURLProtocol.requested.isEmpty, "no request with suggestions off")
    }

    func testOpenTabsFromStore() {
        let store = TabStore(sceneIdentifier: "test-\(UUID())")
        let other = store.open(URL(string: "https://kite.example/tab")!, select: false, title: "Kite tab")
        store.open(URL(string: "https://kite.example/current")!, title: "Current kite")
        let engine = makeEngine(remote: false)
        var last: [Suggestion] = []
        engine.query("kite", store: store) { last = $0 }
        XCTAssertTrue(last.contains { $0.kind == .openTab && $0.tabID == other.id })
        XCTAssertFalse(last.contains { $0.title == "Current kite" }, "not the tab on screen")
        engine.query("  ", store: store) { last = $0 }
        XCTAssertTrue(last.isEmpty)
    }
}
