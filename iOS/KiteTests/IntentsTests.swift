import XCTest
@testable import Kite

/// Home Screen quick actions and the App Intents for Shortcuts and Siri.
@MainActor
final class IntentsTests: XCTestCase {
    func testOpenURLAndPrivateTabIntents() async throws {
        let browser = try await TestBrowser.browser()
        // A closed loopback port: an error page, never the network.
        let page = URL(string: "http://127.0.0.1:9/intent")!
        var open = OpenURLInKiteIntent()
        open.url = page
        _ = try await open.perform()
        let opened = try XCTUnwrap(browser.store.visibleTabs.last { $0.url == page })
        TestBrowser.close(opened)

        _ = try await NewPrivateTabIntent().perform()
        let secret = try XCTUnwrap(browser.store.selected)
        XCTAssertTrue(secret.isPrivate)
        TestBrowser.close(secret)
        browser.store.setPrivate(false)
        browser.view.endEditing(true)
        XCTAssertEqual(KiteShortcuts.appShortcuts.count, 3)
    }

    func testQuickActionsAreDeclared() {
        let items = Bundle.main.infoDictionary?["UIApplicationShortcutItems"] as? [[String: Any]] ?? []
        XCTAssertEqual(items.compactMap { $0["UIApplicationShortcutItemType"] as? String }, ["newTab", "newPrivateTab"])
        XCTAssertEqual(items.compactMap { $0["UIApplicationShortcutItemTitle"] as? String }, ["New Tab", "New Private Tab"])
    }
}
