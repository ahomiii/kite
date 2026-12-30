import XCTest
@testable import Kite

@MainActor
final class BookmarkStoreTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = temporaryFolder()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func url(_ text: String) -> URL { URL(string: text)! }

    func testFavoritesFolderAlwaysFirst() {
        let store = BookmarkStore(file: nil)
        XCTAssertEqual(store.root.children?.first?.title, "Favorites")
        XCTAssertTrue(store.isFavorites(store.favorites))
        store.remove(store.favorites)
        XCTAssertNotNil(store.root.children?.first { store.isFavorites($0) }, "Favorites can't be deleted")
    }

    func testAddLookupRemove() {
        let store = BookmarkStore(file: nil)
        store.add(url: url("https://apple.com/"), title: "Apple", to: store.favorites)
        store.add(url: url("https://apple.com/"), title: "Apple again", to: store.favorites)   // same folder: once
        store.add(url: url("https://news.example/a"), title: "")
        XCTAssertEqual(store.favorites.children?.count, 1)
        XCTAssertTrue(store.isBookmarked(url("https://apple.com")))          // trailing slash ignored
        XCTAssertTrue(store.isBookmarked(url("https://apple.com/#top")))     // fragment ignored
        XCTAssertTrue(store.isFavorite(url("https://apple.com")))
        XCTAssertEqual(store.node(for: url("https://news.example/a"))?.title, "news.example")
        XCTAssertNil(store.add(url: url("javascript:alert(1)"), title: "x"))
        store.remove(url: url("https://apple.com"))
        XCTAssertFalse(store.isBookmarked(url("https://apple.com")))
    }

    func testFoldersMoveAndReorder() {
        let store = BookmarkStore(file: nil)
        let work = store.addFolder(title: "Work")
        let inner = store.addFolder(title: "Inner", to: work)
        let a = store.add(url: url("https://a.example"), title: "A", to: work)!
        let b = store.add(url: url("https://b.example"), title: "B", to: work)!
        let c = store.add(url: url("https://c.example"), title: "C", to: work)!
        XCTAssertEqual(work.children?.map(\.title), ["Inner", "A", "B", "C"])
        store.move(c, to: work, index: 1)
        XCTAssertEqual(work.children?.map(\.title), ["Inner", "C", "A", "B"])
        store.move(c, to: work, index: 4)                                       // index before removal
        XCTAssertEqual(work.children?.map(\.title), ["Inner", "A", "B", "C"])
        store.move(a, to: inner, index: 0)
        XCTAssertEqual(inner.children?.map(\.title), ["A"])
        XCTAssertEqual(work.bookmarkCount, 3)
        store.move(work, to: inner, index: 0)                                   // into its own subfolder: refused
        XCTAssertTrue(store.location(of: work)?.parent === store.root)
        store.update(b, title: "Bee", url: url("https://bee.example"))
        XCTAssertTrue(store.isBookmarked(url("https://bee.example")))
        XCTAssertFalse(store.isBookmarked(url("https://b.example")))
        XCTAssertEqual(store.search("bee").map(\.title), ["Bee"])
        XCTAssertEqual(store.folders().map(\.node.title), ["Bookmarks", "Favorites", "Work", "Inner"])
    }

    func testPersistsToFile() {
        let file = folder.appendingPathComponent("Bookmarks.plist")
        let store = BookmarkStore(file: file)
        store.add(url: url("https://saved.example"), title: "Saved", to: store.favorites)
        store.addFolder(title: "Folder")
        store.flush()
        let reopened = BookmarkStore(file: file)
        reopened.preload()
        XCTAssertEqual(reopened.favorites.children?.first?.title, "Saved")
        XCTAssertEqual(reopened.root.children?.map(\.title), ["Favorites", "Folder"])
        XCTAssertTrue(reopened.isBookmarked(url("https://saved.example")))
    }

    func testNetscapeExportImportRoundTrip() {
        let store = BookmarkStore(file: nil)
        store.add(url: url("https://fav.example/?a=1&b=2"), title: "Fav <1> & \"2\"", to: store.favorites)
        let folder = store.addFolder(title: "Reading & Co")
        store.add(url: url("https://deep.example/"), title: "Deep", to: folder)
        let html = store.exportHTML()
        XCTAssertTrue(html.hasPrefix("<!DOCTYPE NETSCAPE-Bookmark-file-1>"))
        XCTAssertTrue(html.contains("PERSONAL_TOOLBAR_FOLDER=\"true\">Favorites</H3>"))
        XCTAssertTrue(html.contains("Fav &lt;1&gt; &amp; &quot;2&quot;"))

        let other = BookmarkStore(file: nil)
        XCTAssertEqual(other.importHTML(html), 2)
        let imported = other.root.children?.last
        XCTAssertEqual(imported?.title, "Imported")
        XCTAssertEqual(imported?.children?.map(\.title), ["Favorites", "Reading & Co"])
        XCTAssertEqual(imported?.children?.first?.children?.first?.title, "Fav <1> & \"2\"")
        XCTAssertEqual(imported?.children?.first?.children?.first?.url?.absoluteString, "https://fav.example/?a=1&b=2")
        XCTAssertTrue(other.isBookmarked(url("https://deep.example")))
    }

    func testImportsChromeFileAndSkipsScripts() {
        let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <DL><p>
            <DT><H3 ADD_DATE="1700000000" PERSONAL_TOOLBAR_FOLDER="true">Bookmarks bar</H3>
            <DL><p>
                <DT><A HREF="https://example.com/" ADD_DATE="1700000001" ICON="data:image/png;base64,AAA">Example</A>
                <DT><A HREF="javascript:alert(1)">Bookmarklet</A>
                <DT><H3>Nested</H3>
                <DL><p>
                    <DT><A HREF="https://nested.example/">Nested page</A>
                </DL><p>
            </DL><p>
        </DL><p>
        """
        let store = BookmarkStore(file: nil)
        XCTAssertEqual(store.importHTML(html), 2)
        let bar = store.root.children?.last?.children?.first
        XCTAssertEqual(bar?.title, "Bookmarks bar")
        XCTAssertEqual(bar?.children?.map(\.title), ["Example", "Nested"])
        XCTAssertEqual(bar?.children?.first?.added.timeIntervalSince1970 ?? 0, 1_700_000_001, accuracy: 1)
        XCTAssertEqual(store.importHTML("<html>nothing here</html>"), 0)
    }

    func testReadingList() {
        let file = folder.appendingPathComponent("ReadingList.plist")
        let list = ReadingList(file: file)
        list.add(url: url("https://one.example/a"), title: "One")
        list.add(url: url("https://two.example/b"), title: "Two")
        list.add(url: url("ftp://nope.example/"), title: "No")
        XCTAssertEqual(list.items.map(\.title), ["Two", "One"])
        let one = list.items[1]
        list.setRead(one.id, true)
        XCTAssertEqual(list.unread.map(\.title), ["Two"])
        XCTAssertEqual(list.sortedItems.map(\.title), ["Two", "One"])
        list.add(url: url("https://one.example/a#frag"), title: "")              // back on top, unread
        XCTAssertEqual(list.items.map(\.title), ["One", "Two"])
        XCTAssertFalse(list.items[0].read)
        XCTAssertTrue(list.contains(url("https://two.example/b")))
        list.markRead(url: url("https://two.example/b"))
        XCTAssertTrue(list.items[1].read)
        list.flush()
        let reopened = ReadingList(file: file)
        XCTAssertEqual(reopened.items.map(\.title), ["One", "Two"])
        reopened.remove(reopened.items[0].id)
        reopened.removeAll(read: true)
        XCTAssertTrue(reopened.items.isEmpty)
    }
}
