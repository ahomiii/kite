import XCTest
import CoreSpotlight
@testable import Kite

/// Spotlight: what is indexed and what a tapped result opens.
@MainActor
final class SpotlightTests: XCTestCase {
    func testSpotlightEntriesAndResults() throws {
        let page = URL(string: "https://spotlight.kite.test/page")!
        let node = try XCTUnwrap(BookmarkStore.shared.add(url: page, title: "Spotlight Page"))
        defer { BookmarkStore.shared.remove(node) }
        ReadingList.shared.add(url: URL(string: "https://spotlight.kite.test/later")!, title: "Read Later")
        let later = try XCTUnwrap(ReadingList.shared.items.first { $0.title == "Read Later" })
        defer { ReadingList.shared.remove(later.id) }

        let entries = SpotlightIndex.entries()
        let bookmark = try XCTUnwrap(entries.first { $0.url == page })
        XCTAssertEqual(bookmark.domain, SpotlightIndex.bookmarksDomain)
        XCTAssertTrue(entries.contains { $0.domain == SpotlightIndex.readingListDomain && $0.title == "Read Later" })

        let item = SpotlightIndex.item(bookmark)
        XCTAssertEqual(item.attributeSet.title, "Spotlight Page")
        XCTAssertEqual(item.attributeSet.url, page)

        let activity = NSUserActivity(activityType: CSSearchableItemActionType)
        activity.userInfo = [CSSearchableItemActivityIdentifier: bookmark.id]
        XCTAssertEqual(SpotlightIndex.url(for: activity), page)
        activity.userInfo = [CSSearchableItemActivityIdentifier: "r:" + later.id.uuidString]
        XCTAssertEqual(SpotlightIndex.url(for: activity)?.lastPathComponent, "later")
    }

    /// The "nothing changed" check must hold across launches: a fixed digest for a fixed list
    /// (a per-process seeded hash re-indexed everything at every launch).
    func testDigestIsStableAndChangesWithTheList() {
        let a = SpotlightIndex.Entry(id: "b:1", domain: SpotlightIndex.bookmarksDomain, title: "A", url: URL(string: "https://a.example/")!)
        let b = SpotlightIndex.Entry(id: "r:2", domain: SpotlightIndex.readingListDomain, title: "B", url: URL(string: "https://b.example/")!)
        // SHA-256 of the fields: the same value in every process.
        XCTAssertEqual(SpotlightIndex.digest(of: [a, b]), "7de0d9480f1778fcfa239c5e6cde21163f173fa9e172bddb8a33d065ad3a234c")
        XCTAssertNotEqual(SpotlightIndex.digest(of: [a, b]), SpotlightIndex.digest(of: [b, a]))
        XCTAssertNotEqual(SpotlightIndex.digest(of: [a]), SpotlightIndex.digest(of: [a, b]))
        let renamed = SpotlightIndex.Entry(id: "b:1", domain: SpotlightIndex.bookmarksDomain, title: "A2", url: a.url)
        XCTAssertNotEqual(SpotlightIndex.digest(of: [renamed, b]), SpotlightIndex.digest(of: [a, b]))
    }
}
