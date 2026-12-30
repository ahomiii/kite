import XCTest
import WebKit
@testable import Kite

/// Web Inspector is off by default and follows its switch in every open tab.
@MainActor
final class WebInspectorTests: XCTestCase {
    override func tearDown() async throws {
        Preferences.shared.defaults.removeObject(forKey: "webInspector")
    }

    func testOffByDefaultAndAppliedToOpenTabs() {
        Preferences.shared.defaults.removeObject(forKey: "webInspector")
        let store = TabStore(sceneIdentifier: "inspector-\(UUID().uuidString)")
        TabLifecycle.shared.register(store)
        let normal = store.open(URL(string: "about:blank"), isPrivate: false)
        let secret = store.open(URL(string: "about:blank"), isPrivate: true)
        let normalView = normal.ensureWebView(), privateView = secret.ensureWebView()
        XCTAssertFalse(Preferences.shared.webInspector)
        XCTAssertFalse(normalView.isInspectable)
        XCTAssertFalse(privateView.isInspectable)

        Preferences.shared.webInspector = true
        XCTAssertTrue(normalView.isInspectable, "an open tab follows the switch at once")
        XCTAssertTrue(privateView.isInspectable, "private tabs follow it too, as on the Mac")
        XCTAssertTrue(store.open(nil).ensureWebView().isInspectable, "new tabs start with it")

        Preferences.shared.webInspector = false
        XCTAssertFalse(normalView.isInspectable)
        XCTAssertFalse(privateView.isInspectable)
        store.closeAll(isPrivate: true)
        store.closeAll(isPrivate: false)
    }
}
