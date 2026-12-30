import XCTest
@testable import BlockerKit
@testable import Kite

/// Bugs fixed in files and timers: damaged stores, downloads on disk, a closed tab's picture,
/// filter updates in the background.
@MainActor
final class RegressionStoreTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws { folder = temporaryFolder() }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// A damaged bookmarks file was replaced by an empty one: nothing left to rescue.
    func testADamagedStoreIsSetAsideNotOverwritten() throws {
        let url = folder.appendingPathComponent("list.plist")
        let damaged = Data("not a property list".utf8)
        try damaged.write(to: url)
        let file = PlistFile<[String]>(url: url, label: "regression.damaged")
        XCTAssertNil(file.read())
        file.write(["new"])
        file.flush()
        XCTAssertEqual(file.read(), ["new"], "the store goes on")
        let others = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.lastPathComponent != "list.plist" }
        XCTAssertEqual(try others.map { try Data(contentsOf: $0) }, [damaged], "the old bytes are kept beside it")
    }

    /// A file that is there but can't be read (a locked phone) was written over.
    func testAnUnreadableStoreIsLeftAlone() throws {
        let url = folder.appendingPathComponent("list.plist")
        let first = PlistFile<[String]>(url: url, label: "regression.first")
        first.write(["kept"])
        first.flush()
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        XCTAssertThrowsError(try Data(contentsOf: url))
        let file = PlistFile<[String]>(url: url, label: "regression.unreadable")
        XCTAssertNil(file.read())
        file.write([])
        file.flush()
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertEqual(PlistFile<[String]>(url: url, label: "regression.again").read(), ["kept"])
    }

    private func names() -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: Downloads.folder.path)) ?? [])
    }

    /// The Files app showed half a file, and iOS ending the background time left the download
    /// "downloading".
    func testAnUnfinishedDownloadIsNotInFilesAndPausesAtOnce() async throws {
        let server = try HeaderServer()
        try await server.start()
        defer { server.stop() }
        server.file("/regression-half.bin", Data(repeating: 7, count: 256 * 1024), stall: true)
        let before = names()
        let tab = try await TestBrowser.openTab()
        defer { TestBrowser.close(tab) }
        Downloads.shared.start(try XCTUnwrap(URL(string: server.base + "/regression-half.bin")), in: tab)
        let running = await TestBrowser.wait { Downloads.shared.items.contains { $0.source?.path == "/regression-half.bin" && $0.received > 0 } }
        XCTAssertTrue(running)
        let item = try XCTUnwrap(Downloads.shared.items.last { $0.source?.path == "/regression-half.bin" })
        defer { Downloads.shared.remove(item, deleteFile: true) }
        XCTAssertEqual(names(), before, "nothing in the Downloads folder yet")
        XCTAssertNil(item.fileURL)

        Downloads.shared.backgroundTimeEnded()
        // iOS suspends the app when this returns: no answer of WebKit's comes in time.
        XCTAssertEqual(item.state, .paused)
        XCTAssertFalse(Downloads.shared.holdsBackgroundTask)
        await TestBrowser.wait(timeout: 1) { false }
        XCTAssertEqual(item.state, .paused, "and it stays Paused")
        XCTAssertEqual(names(), before)
    }

    /// A name with a path in the saved list pointed out of the Downloads folder: deleting that
    /// entry deleted the file there.
    func testASavedDownloadNeverPointsOutsideTheFolder() async throws {
        struct Record: Codable { var filename: String; var source: URL?; var file: String; var size: Int64; var date: Date }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let listFile = support.appendingPathComponent("Downloads.plist")
        let saved = try? Data(contentsOf: listFile)
        let inside = "regression-\(UUID().uuidString).txt", outside = "regression-\(UUID().uuidString).txt"
        let insideURL = Downloads.folder.appendingPathComponent(inside)
        let outsideURL = Downloads.folder.deletingLastPathComponent().appendingPathComponent(outside)
        try Data("in".utf8).write(to: insideURL)
        try Data("out".utf8).write(to: outsideURL)
        let records = [inside, "../" + outside, "..", "."].map { Record(filename: $0, source: nil, file: $0, size: 2, date: Date()) }
        try PropertyListEncoder().encode(records).write(to: listFile)
        // A list of its own: the app's was read long ago.
        let downloads = Downloads()
        let items = downloads.loadedItems
        for item in items { downloads.remove(item, deleteFile: true) }
        Look.stored("saveQueue", of: downloads, as: DispatchQueue.self)?.sync {}
        if let saved { try saved.write(to: listFile) } else { try? FileManager.default.removeItem(at: listFile) }
        XCTAssertEqual(items.map(\.filename), [inside])
        XCTAssertFalse(FileManager.default.fileExists(atPath: insideURL.path), "its own file is deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideURL.path), "the one outside isn't")
        try? FileManager.default.removeItem(at: outsideURL)
    }

    /// The picture of a tab closed in a group that isn't on screen stayed on disk.
    func testClosingATabInAnotherGroupDeletesItsPicture() async throws {
        let store = TabStore(sceneIdentifier: "regression-\(UUID().uuidString)")
        TabLifecycle.shared.register(store)
        defer { store.closeEverything() }
        store.open(URL(string: "about:blank#shown"))
        let tab = store.open(URL(string: "about:blank#grouped"), select: false)
        _ = store.newGroup(title: "Other", with: [tab], show: false)
        XCTAssertFalse(store.visibleTabs.contains { $0 === tab })
        tab.snapshot = UIImage(data: pngData(size: 40))
        let file = SnapshotStore.directory.appendingPathComponent(tab.id.uuidString + ".jpg")
        let written = await TestBrowser.wait(timeout: 10) { FileManager.default.fileExists(atPath: file.path) }
        XCTAssertTrue(written)
        store.close(tab)
        let gone = await TestBrowser.wait(timeout: 1) { !FileManager.default.fileExists(atPath: file.path) }
        XCTAssertTrue(gone)
        SnapshotStore.shared.remove(tab.id)
    }

    /// Kite playing audio in the background was woken by the filter update timers.
    func testFilterUpdateTimersStopInTheBackground() {
        let scheduler = UpdateScheduler(identifier: "regression", interval: 3600)
        defer { scheduler.invalidate() }
        scheduler.start(lastCheck: Date()) {}
        XCTAssertTrue(scheduler.isArmed)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertFalse(scheduler.isArmed)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertTrue(scheduler.isArmed, "and go on when Kite is back")
    }
}
