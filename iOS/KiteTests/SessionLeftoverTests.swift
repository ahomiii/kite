import XCTest
@testable import Kite

/// iOS gives the window a new scene after the app is swiped away in the app switcher: the
/// tabs saved under the old scene are the next window's (SessionStore.restore).
@MainActor
final class SessionLeftoverTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("KiteSessions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func write(_ name: String, savedAgo seconds: TimeInterval) throws {
        let url = directory.appendingPathComponent(name)
        try Data([1]).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-seconds)], ofItemAtPath: url.path)
    }

    func testLeftoversAreTheFilesNoOpenSceneOwnsNewestFirst() throws {
        try write("old.plist", savedAgo: 3_000)
        try write("open.plist", savedAgo: 10)
        try write("recent.plist", savedAgo: 60)
        try write("notes.txt", savedAgo: 1)
        let found = SessionStore.leftovers(in: directory, openScenes: ["open"])
        XCTAssertEqual(found.map(\.lastPathComponent), ["recent.plist", "old.plist"])
    }

    func testNoLeftoversWhenEveryFileIsOwnedOrTheFolderIsMissing() throws {
        try write("a.plist", savedAgo: 5)
        XCTAssertTrue(SessionStore.leftovers(in: directory, openScenes: ["a"]).isEmpty)
        XCTAssertTrue(SessionStore.leftovers(in: directory.appendingPathComponent("none"), openScenes: []).isEmpty)
    }

    private func writeSession(_ name: String, host: String, savedAgo seconds: TimeInterval) throws {
        let tab = SessionStore.TabRecord(id: UUID(), url: URL(string: "https://\(host)/"), title: host, state: nil, lastActive: Date())
        let data = try PropertyListEncoder().encode(SessionStore.WindowRecord(tabs: [tab], selected: tab.id))
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-seconds)], ofItemAtPath: url.path)
    }

    private func hosts(_ data: Data?) throws -> [String] {
        guard let data else { return [] }
        return try PropertyListDecoder().decode(SessionStore.WindowRecord.self, from: data).tabs.compactMap { $0.url?.host }
    }

    func testANewSceneTakesTheNewestLeftoverAndOlderOnesGo() throws {
        try writeSession("old.plist", host: "old.kite.test", savedAgo: 5_000)
        try writeSession("swiped-away.plist", host: "last.kite.test", savedAgo: 30)
        try writeSession("other-window.plist", host: "open.kite.test", savedAgo: 5)
        let own = directory.appendingPathComponent("new-scene.plist")
        let data = SessionStore.adoptLeftover(in: directory, as: own, openScenes: ["other-window", "new-scene"])
        XCTAssertEqual(try hosts(data), ["last.kite.test"])
        XCTAssertEqual(try hosts(try Data(contentsOf: own)), ["last.kite.test"], "saved under the new scene")
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(names, ["new-scene.plist", "other-window.plist"], "the open window's tabs stay, old leftovers go")
        // Nothing is left to take a second time.
        XCTAssertNil(SessionStore.adoptLeftover(in: directory, as: directory.appendingPathComponent("third.plist"),
                                                openScenes: ["other-window", "new-scene"]))
    }

    func testAnUnreadableLeftoverIsSkippedForTheNextOne() throws {
        try write("broken.plist", savedAgo: 1)
        try writeSession("good.plist", host: "good.kite.test", savedAgo: 100)
        let own = directory.appendingPathComponent("new-scene.plist")
        XCTAssertEqual(try hosts(SessionStore.adoptLeftover(in: directory, as: own, openScenes: ["new-scene"])), ["good.kite.test"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["new-scene.plist"])
    }
}
