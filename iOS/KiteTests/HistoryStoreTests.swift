import XCTest
@testable import Kite

final class HistoryStoreTests: XCTestCase {
    private var folder: URL!
    private var store: HistoryStore!

    override func setUp() {
        folder = temporaryFolder()
        store = HistoryStore(path: folder.appendingPathComponent("History.sqlite").path)
    }

    override func tearDown() {
        store = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func list(query: String = "", limit: Int = 100) -> [HistoryStore.Entry] {
        let done = expectation(description: "list")
        var result: [HistoryStore.Entry] = []
        store.list(query: query, limit: limit) { result = $0; done.fulfill() }
        wait(for: [done], timeout: 5)
        return result
    }

    private func search(_ text: String, limit: Int = 8) -> [HistoryStore.Entry] {
        let done = expectation(description: "search")
        var result: [HistoryStore.Entry] = []
        store.search(text, limit: limit) { result = $0; done.fulfill() }
        wait(for: [done], timeout: 5)
        return result
    }

    private func url(_ text: String) -> URL { URL(string: text)! }

    func testRecordsHTTPPagesOnlyNewestFirstWithoutFragments() {
        let now = Date()
        store.recordVisit(url: url("https://a.example/page#one"), title: "A", date: now.addingTimeInterval(-60))
        store.recordVisit(url: url("https://a.example/page#two"), title: "", date: now)       // same page, title kept
        store.recordVisit(url: url("https://b.example/"), title: "B", date: now.addingTimeInterval(-30))
        store.recordVisit(url: url("about:blank"), title: "Blank")
        store.recordVisit(url: url("file:///tmp/x.html"), title: "File")
        let rows = list()
        XCTAssertEqual(rows.map(\.url.absoluteString), ["https://a.example/page", "https://b.example/"])
        XCTAssertEqual(rows[0].title, "A")
        XCTAssertEqual(rows[0].visits, 2)
    }

    func testListFiltersByTitleAndURL() {
        store.recordVisit(url: url("https://kite.example/"), title: "Kite browser")
        store.recordVisit(url: url("https://other.example/kites"), title: "Other")
        store.recordVisit(url: url("https://none.example/"), title: "Nothing")
        XCTAssertEqual(Set(list(query: "KITE").map(\.url.host)), ["kite.example", "other.example"])
        XCTAssertEqual(list(query: "100%").count, 0)   // LIKE wildcards are escaped
    }

    func testSearchRanksHostPrefixByFrecency() {
        let now = Date()
        for _ in 0..<5 { store.recordVisit(url: url("https://www.apple.com/"), title: "Apple", date: now) }
        store.recordVisit(url: url("https://apps.example/"), title: "Apps", date: now.addingTimeInterval(-86400 * 30))
        store.recordVisit(url: url("https://news.example/apple-story"), title: "An apple story", date: now)
        let rows = search("app")
        XCTAssertEqual(rows.first?.url.host, "www.apple.com")
        XCTAssertEqual(rows.dropFirst().first?.url.host, "apps.example")
        // Text anywhere (title / URL) is found too, after host matches.
        XCTAssertTrue(search("story").contains { $0.url.host == "news.example" })
    }

    func testNewerSearchSupersedesOlder() {
        for index in 0..<50 { store.recordVisit(url: url("https://site\(index).example/"), title: "Site \(index)") }
        store.flush()
        let latest = expectation(description: "latest")
        var calls = 0
        let lock = NSLock()
        for text in ["s", "si", "sit", "site"] {
            store.search(text) { _ in
                lock.withLock { calls += 1 }
                if text == "site" { latest.fulfill() }
            }
        }
        wait(for: [latest], timeout: 5)
        store.flush()
        // Queued older searches are skipped (at most the one already running completes).
        XCTAssertLessThanOrEqual(lock.withLock { calls }, 2)
    }

    func testDeleteURLAndTimeRangeKeepsOlderVisits() {
        let now = Date()
        store.recordVisit(url: url("https://old.example/"), title: "Old", date: now.addingTimeInterval(-3 * 86400))
        store.recordVisit(url: url("https://old.example/"), title: "Old", date: now.addingTimeInterval(-60))
        store.recordVisit(url: url("https://new.example/"), title: "New", date: now.addingTimeInterval(-120))
        store.recordVisit(url: url("https://gone.example/"), title: "Gone", date: now.addingTimeInterval(-86400))

        let deleted = expectation(description: "delete")
        store.delete(since: now.addingTimeInterval(-3600)) { deleted.fulfill() }
        wait(for: [deleted], timeout: 5)
        var rows = list()
        XCTAssertEqual(rows.map(\.url.host), ["gone.example", "old.example"])
        let old = rows.first { $0.url.host == "old.example" }!
        XCTAssertEqual(old.visits, 1)
        XCTAssertEqual(old.lastVisit.timeIntervalSince1970, now.addingTimeInterval(-3 * 86400).timeIntervalSince1970, accuracy: 1)

        store.delete(url: url("https://gone.example/#x"))
        rows = list()
        XCTAssertEqual(rows.map(\.url.host), ["old.example"])

        let cleared = expectation(description: "clear")
        store.clear { cleared.fulfill() }
        wait(for: [cleared], timeout: 5)
        XCTAssertTrue(list().isEmpty)
    }

    func testTopSitesOnePerHostByFrecency() {
        let now = Date()
        for _ in 0..<4 { store.recordVisit(url: url("https://a.example/1"), title: "A1", date: now) }
        for _ in 0..<3 { store.recordVisit(url: url("https://a.example/2"), title: "A2", date: now) }
        for _ in 0..<2 { store.recordVisit(url: url("https://b.example/"), title: "B", date: now) }
        store.recordVisit(url: url("https://c.example/"), title: "C", date: now.addingTimeInterval(-90 * 86400))
        let done = expectation(description: "top")
        var rows: [HistoryStore.Entry] = []
        store.topSites(limit: 3) { rows = $0; done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(rows.map(\.title), ["A1", "B", "C"])
    }

    func testPersistsAcrossOpens() {
        store.recordVisit(url: url("https://persist.example/"), title: "Persist")
        store.flush()
        store = HistoryStore(path: folder.appendingPathComponent("History.sqlite").path)
        XCTAssertEqual(list().first?.title, "Persist")
    }

    @MainActor
    func testCachedTopSitesForStartPage() {
        store.recordVisit(url: url("https://start.example/"), title: "Start")
        XCTAssertEqual(store.cachedTopSites().first?.title, "Start")
    }
}
