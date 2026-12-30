import XCTest
@testable import Kite

/// Close Tabs: After One Day closes only old, hidden, normal tabs.
@MainActor
final class AutoCloseTabsTests: XCTestCase {
    func testCloseTabsAfterOneDay() {
        defer { Preferences.shared.closeTabsAfterDays = 0 }
        let store = TabStore(sceneIdentifier: "autoclose-\(UUID().uuidString)")
        let old = store.open(URL(string: "https://old.kite.test/"))
        let recent = store.open(URL(string: "https://recent.kite.test/"))
        let shown = store.open(URL(string: "https://shown.kite.test/"))
        let secret = store.open(URL(string: "https://private.kite.test/"), isPrivate: true)
        store.setPrivate(false)
        store.select(shown)
        let now = Date()
        old.lastActive = now.addingTimeInterval(-2 * 86_400)
        recent.lastActive = now.addingTimeInterval(-3_600)
        shown.lastActive = now.addingTimeInterval(-5 * 86_400)
        secret.lastActive = now.addingTimeInterval(-5 * 86_400)

        Preferences.shared.closeTabsAfterDays = 0
        XCTAssertEqual(AutoCloseTabs.sweep(now: now, stores: [store]), 0, "Manually closes nothing")

        Preferences.shared.closeTabsAfterDays = 1
        XCTAssertEqual(AutoCloseTabs.sweep(now: now, stores: [store]), 1)
        XCTAssertEqual(store.tabs.map(\.url?.host), ["recent.kite.test", "shown.kite.test"], "never the tab on screen")
        XCTAssertEqual(store.privateTabs.count, 1, "private tabs stay")
        XCTAssertEqual(RecentlyClosed.shared.entries(for: store).first?.url?.host, "old.kite.test")
        store.closeAll(isPrivate: true)
    }
}
