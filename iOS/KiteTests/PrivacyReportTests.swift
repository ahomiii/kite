import XCTest
@testable import Kite

@MainActor
final class PrivacyReportTests: XCTestCase {
    private func makeStore() -> (PrivacyReportStore, URL) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("privacy-\(UUID().uuidString).json")
        let store = PrivacyReportStore(file: file)
        store.flushDelay = 0.05
        return (store, file)
    }

    func testBatchesFoldsByDomainAndPersists() async throws {
        let (store, file) = makeStore()
        defer { try? FileManager.default.removeItem(at: file) }
        store.load()
        for _ in 0..<3 { store.record(blockedHost: "securepubads.g.doubleclick.net", pageHost: "www.bbc.co.uk") }
        store.record(blockedHost: "stats.g.doubleclick.net", pageHost: "news.bbc.co.uk")
        store.record(blockedHost: "www.google-analytics.com", pageHost: "edition.cnn.com")
        XCTAssertTrue(store.model.days.isEmpty, "nothing is folded on the hot path")
        await store.settle()
        let summary = store.summary()
        XCTAssertEqual(summary.last7Days, 5)
        XCTAssertEqual(summary.last30Days, 5)
        XCTAssertEqual(summary.topTrackers.first, .init(name: "doubleclick.net", count: 4))
        XCTAssertEqual(summary.topSites.first, .init(name: "bbc.co.uk", count: 4))
        XCTAssertEqual(summary.sites, 2)
        XCTAssertEqual(summary.trackers, 2)

        // Written to disk and read back by a new store.
        let written = await TestBrowser.wait(timeout: 3) { FileManager.default.fileExists(atPath: file.path) }
        XCTAssertTrue(written)
        let reopened = PrivacyReportStore(file: file)
        reopened.load()
        await reopened.settle()
        XCTAssertEqual(reopened.summary(), summary)
    }

    func testWindowsAndRetention() async {
        let (store, file) = makeStore()
        defer { try? FileManager.default.removeItem(at: file) }
        let now = Date()
        store.record(blockedHost: "a.tracker.example", pageHost: "site.example", date: now)
        store.record(blockedHost: "a.tracker.example", pageHost: "site.example", date: now.addingTimeInterval(-3 * 86_400))
        store.record(blockedHost: "b.tracker.example", pageHost: "site.example", date: now.addingTimeInterval(-10 * 86_400))
        store.record(blockedHost: "c.tracker.example", pageHost: "site.example", date: now.addingTimeInterval(-40 * 86_400))
        await store.settle()
        let summary = store.summary()
        XCTAssertEqual(summary.last7Days, 2)
        XCTAssertEqual(summary.last30Days, 3, "older than 30 days is dropped")
        XCTAssertFalse(store.model.days.keys.contains(PrivacyReportStore.day(for: now.addingTimeInterval(-40 * 86_400))))
        let report = store.report(lifetimeTotal: 1)
        XCTAssertEqual(report.blockedTotal, 3, "never less than what the report shows")
        XCTAssertEqual(report.blockedLast7Days, 2)
        XCTAssertEqual(report.sitesProtected, 1)
        XCTAssertEqual(report.topBlocked.first?.name, "tracker.example")
    }

    func testClear() async {
        let (store, file) = makeStore()
        defer { try? FileManager.default.removeItem(at: file) }
        store.record(blockedHost: "x.example", pageHost: nil)
        await store.settle()
        XCTAssertEqual(store.summary().last30Days, 1)
        XCTAssertEqual(store.summary().sites, 0, "a block without a page counts, without a site")
        store.clear()
        XCTAssertEqual(store.summary(), PrivacyReportStore.Summary())
    }

    func testBackgroundRefreshDate() {
        let now = Date()
        XCTAssertEqual(BlockerBackgroundUpdates.nextDate(lastCheck: nil, now: now), now.addingTimeInterval(3600))
        XCTAssertEqual(BlockerBackgroundUpdates.nextDate(lastCheck: now.addingTimeInterval(-3600), now: now),
                       now.addingTimeInterval(23 * 3600))
    }

    func testExceptionSiteParsing() {
        XCTAssertEqual(ShieldsExceptionsViewController.site(from: " https://www.bbc.co.uk/news "), "bbc.co.uk")
        XCTAssertEqual(ShieldsExceptionsViewController.site(from: "News.Example.com"), "example.com")
        XCTAssertNil(ShieldsExceptionsViewController.site(from: "not a site"))
        XCTAssertNil(ShieldsExceptionsViewController.site(from: ""))
    }
}
