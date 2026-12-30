import XCTest
import WebKit
@testable import Kite

/// Global Privacy Control against a loopback server: the `Sec-GPC: 1` header on the page
/// and its frame, `navigator.globalPrivacyControl`, and neither when it is off. Both
/// paths: iOS 27's public preference and the iOS 17–26 fallback (forced).
@MainActor
final class GlobalPrivacyControlTests: XCTestCase {
    private var server: HeaderServer!
    private var tabs: [Tab] = []

    override func setUp() async throws {
        server = try HeaderServer()
        try await server.start()
        server.html("/frame", "<p>frame</p>")
    }

    override func tearDown() async throws {
        tabs.forEach(TestBrowser.close)
        tabs = []
        server.stop()
        GlobalPrivacyControl.forceFallback = false
        Preferences.shared.defaults.removeObject(forKey: GlobalPrivacyControl.key)
    }

    /// Loads `path` (with an iframe of /frame) in a new tab; returns the property's value.
    private func visit(_ path: String) async throws -> String {
        server.html(path, "<!doctype html><title>gpc</title><iframe src=\"/frame\"></iframe>")
        let tab = try await TestBrowser.openTab()
        tabs.append(tab)
        let loaded = await TestBrowser.load(tab, URL(string: server.base + path)!)
        XCTAssertTrue(loaded, "page loaded")
        await TestBrowser.wait { self.server.headers("/frame") != nil }
        return await TestBrowser.js(tab, "return String(navigator.globalPrivacyControl)")
    }

    func testOnByDefault() {
        Preferences.shared.defaults.removeObject(forKey: GlobalPrivacyControl.key)
        XCTAssertTrue(Preferences.shared.globalPrivacyControl)
    }

    func testHeaderAndPropertyWhenOn() async throws {
        Preferences.shared.globalPrivacyControl = true
        let value = try await visit("/on")
        XCTAssertEqual(server.headers("/on")?["sec-gpc"], "1")
        XCTAssertEqual(server.headers("/frame")?["sec-gpc"], "1", "the frame's request too")
        XCTAssertEqual(value, "true")
    }

    func testNothingWhenOff() async throws {
        Preferences.shared.globalPrivacyControl = false
        let value = try await visit("/off")
        XCTAssertNotNil(server.headers("/off"))
        XCTAssertNil(server.headers("/off")?["sec-gpc"])
        XCTAssertNil(server.headers("/frame")?["sec-gpc"])
        XCTAssertNotEqual(value, "true")
    }

    func testFallbackHeaderAndProperty() async throws {
        Preferences.shared.globalPrivacyControl = true
        GlobalPrivacyControl.forceFallback = true
        // The first controller starts the compile; wait for the list before loading.
        let warm = try await TestBrowser.openTab()
        tabs.append(warm)
        let ready = await TestBrowser.wait { GlobalPrivacyControl.fallbackReady }
        XCTAssertTrue(ready, "header list compiled")
        let value = try await visit("/fallback")
        XCTAssertEqual(server.headers("/fallback")?["sec-gpc"], "1")
        XCTAssertEqual(value, "true")
    }

    func testFallbackOffSendsNothing() async throws {
        Preferences.shared.globalPrivacyControl = false
        GlobalPrivacyControl.forceFallback = true
        let value = try await visit("/fallback-off")
        XCTAssertNil(server.headers("/fallback-off")?["sec-gpc"])
        XCTAssertNotEqual(value, "true")
    }
}
