import XCTest
@testable import Kite

/// The session file: files written by earlier builds keep loading, identical content is not
/// rewritten, and background title ticks schedule no write.
@MainActor
final class SessionStoreTests: XCTestCase {
    private var scene = ""
    private var file: URL { SessionStore.shared.fileForTesting(scene) }
    private var savedRestore = true

    override func setUp() async throws {
        scene = "test-session-\(UUID().uuidString)"
        savedRestore = Preferences.shared.restoreTabs
        Preferences.shared.restoreTabs = true
        try FileManager.default.createDirectory(at: SessionStore.directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        SessionStore.shared.cancelSaveForTesting(scene)
        _ = SessionStore.shared.drainForTesting()
        try? FileManager.default.removeItem(at: file)
        Preferences.shared.restoreTabs = savedRestore
    }

    // MARK: Earlier builds' files

    /// What the first iOS builds wrote (before groups, pinned and muted tabs): the same
    /// Codable shape, so the same bytes.
    private struct RoundOneTab: Codable {
        var id: UUID
        var url: URL?
        var title: String
        var state: Data?
        var lastActive: Date
    }

    private struct RoundOneWindow: Codable {
        var tabs: [RoundOneTab]
        var selected: UUID?
    }

    func testFirstBuildsSessionFileLoads() throws {
        let tabs = (0..<3).map { i in
            RoundOneTab(id: UUID(), url: URL(string: "https://site\(i).example/page?\(i)"), title: "Page \(i)",
                        state: Data((0..<64).map { UInt8(($0 + i) % 256) }), lastActive: Date(timeIntervalSince1970: 1_700_000_000 + Double(i)))
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(RoundOneWindow(tabs: tabs, selected: tabs[1].id)).write(to: file)

        let store = TabStore(sceneIdentifier: scene)
        SessionStore.shared.restore(into: store)
        XCTAssertEqual(store.tabs.map(\.id), tabs.map(\.id), "every tab, in order")
        XCTAssertEqual(store.tabs.map(\.url), tabs.map(\.url))
        XCTAssertEqual(store.tabs.map(\.title), tabs.map(\.title))
        XCTAssertEqual(store.tabs.map(\.interactionState), tabs.map(\.state), "back/forward lists kept")
        XCTAssertEqual(store.selected?.id, tabs[1].id)
        XCTAssertTrue(store.groups.isEmpty)
        XCTAssertFalse(store.tabs.contains { $0.isPinned || $0.isMuted })
    }

    /// A file of the current shape (groups, pinned, muted), and one a newer build wrote with keys
    /// this build doesn't know: both load.
    func testCurrentAndNewerFilesLoad() throws {
        let group = TabGroup(id: UUID(), title: "Trip")
        let pinned = SessionStore.TabRecord(id: UUID(), url: URL(string: "https://a.example/"), title: "A", state: nil, lastActive: Date(),
                                            group: nil, pinned: true, muted: true)
        let grouped = SessionStore.TabRecord(id: UUID(), url: URL(string: "https://b.example/"), title: "B", state: nil, lastActive: Date(),
                                             group: group.id)
        let record = SessionStore.WindowRecord(tabs: [pinned, grouped], selected: pinned.id, groups: [group], currentGroup: nil,
                                               selectedInGroups: [group.id.uuidString: grouped.id])
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        var plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: try encoder.encode(record), format: nil) as? [String: Any])
        plist["futureKey"] = ["anything": 1]
        var tabsList = try XCTUnwrap(plist["tabs"] as? [[String: Any]])
        tabsList[0]["visits"] = 3.5
        plist["tabs"] = tabsList
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: file)

        let store = TabStore(sceneIdentifier: scene)
        SessionStore.shared.restore(into: store)
        XCTAssertEqual(store.tabs.map(\.id), [pinned.id, grouped.id])
        XCTAssertTrue(store.tabs[0].isPinned)
        XCTAssertTrue(store.tabs[0].isMuted)
        XCTAssertEqual(store.groups, [group])
        XCTAssertEqual(store.tabs[1].groupID, group.id)
    }

    /// Saving what was restored writes the same tabs back (and nothing is lost on the way).
    func testRestoredSessionRoundTrips() throws {
        let tabs = (0..<4).map { i in
            RoundOneTab(id: UUID(), url: URL(string: "https://site\(i).example/"), title: "Site \(i)", state: Data([UInt8(i)]), lastActive: Date())
        }
        try PropertyListEncoder().encode(RoundOneWindow(tabs: tabs, selected: tabs[3].id)).write(to: file)   // an XML plist
        let store = TabStore(sceneIdentifier: scene)
        SessionStore.shared.restore(into: store)
        SessionStore.shared.save(store, now: true)
        _ = SessionStore.shared.drainForTesting()
        let written = try PropertyListDecoder().decode(SessionStore.WindowRecord.self, from: Data(contentsOf: file))
        XCTAssertEqual(written.tabs.map(\.id), tabs.map(\.id))
        XCTAssertEqual(written.tabs.map(\.state), tabs.map(\.state))
        XCTAssertEqual(written.selected, tabs[3].id)
    }

    // MARK: Writes

    func testIdenticalContentIsNotRewritten() throws {
        let store = TabStore(sceneIdentifier: scene)
        store.open(URL(string: "https://one.example/")!, title: "One")
        SessionStore.shared.cancelSaveForTesting(scene)
        let start = SessionStore.shared.drainForTesting()
        SessionStore.shared.save(store, now: true)
        var counts = SessionStore.shared.drainForTesting()
        XCTAssertEqual(counts.writes, start.writes + 1)
        SessionStore.shared.save(store, now: true)
        SessionStore.shared.save(store, now: true)
        counts = SessionStore.shared.drainForTesting()
        XCTAssertEqual(counts.writes, start.writes + 1, "the same content: no write")
        XCTAssertEqual(counts.skipped, start.skipped + 2)
        // A change is written; a missing file is written again even with the same content.
        store.open(URL(string: "https://two.example/")!, title: "Two")
        SessionStore.shared.save(store, now: true)
        counts = SessionStore.shared.drainForTesting()
        XCTAssertEqual(counts.writes, start.writes + 2)
        try FileManager.default.removeItem(at: file)
        SessionStore.shared.save(store, now: true)
        counts = SessionStore.shared.drainForTesting()
        XCTAssertEqual(counts.writes, start.writes + 3)
        XCTAssertEqual(try PropertyListDecoder().decode(SessionStore.WindowRecord.self, from: Data(contentsOf: file)).tabs.count, 2)
    }

    func testOnlyChangesInTheFileScheduleASave() {
        let store = TabStore(sceneIdentifier: scene)
        let background = store.open(URL(string: "https://inbox.example/")!, select: false, title: "Inbox")
        let front = store.open(URL(string: "https://front.example/")!, title: "Front")
        XCTAssertTrue(store.selected === front)
        SessionStore.shared.cancelSaveForTesting(scene)

        // A background tab's title ticking, favicons, progress, blocked counts: no save.
        background.title = "Inbox (3)"
        store.tabChanged(background, .title)
        for change: Tab.Change in [.favicon, .progress, .loading, .snapshot, .blocked, .audio] { store.tabChanged(front, change) }
        XCTAssertFalse(SessionStore.shared.isSavePendingForTesting(scene))
        // Private tabs are never in the file.
        let secret = store.open(URL(string: "https://secret.example/")!, isPrivate: true, select: false, title: "Secret")
        SessionStore.shared.cancelSaveForTesting(scene)
        store.tabChanged(secret, .url)
        store.tabChanged(secret, .title)
        XCTAssertFalse(SessionStore.shared.isSavePendingForTesting(scene))
        // The selected tab's title: saved (later); a URL change: saved.
        store.tabChanged(front, .title)
        XCTAssertTrue(SessionStore.shared.isSavePendingForTesting(scene))
        SessionStore.shared.cancelSaveForTesting(scene)
        store.tabChanged(background, .url)
        XCTAssertTrue(SessionStore.shared.isSavePendingForTesting(scene))
    }

    /// A change every half second used to push the save back forever; now the first change's
    /// save runs on time and later ones fold into it.
    func testFrequentChangesDoNotPostponeTheSave() async throws {
        let store = TabStore(sceneIdentifier: scene)
        let tab = store.open(URL(string: "https://ticking.example/")!, title: "0")
        SessionStore.shared.cancelSaveForTesting(scene)
        let start = SessionStore.shared.drainForTesting().writes
        for i in 1...5 {
            tab.title = "\(i)"
            store.tabChanged(tab, .url)
            try await Task.sleep(for: .milliseconds(400))
        }
        XCTAssertGreaterThan(SessionStore.shared.drainForTesting().writes, start, "written within ~1 s of the first change")
        // A title change after a pending URL save doesn't delay it to `titleDelay`.
        SessionStore.shared.cancelSaveForTesting(scene)
        let before = SessionStore.shared.drainForTesting().writes
        tab.title = "after"
        store.tabChanged(tab, .url)
        store.tabChanged(tab, .title)
        try await Task.sleep(for: .milliseconds(1_500))
        XCTAssertEqual(SessionStore.shared.drainForTesting().writes, before + 1)
    }
}
