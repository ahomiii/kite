import LoginSyncKit
import WebKit
import XCTest
@testable import Kite

/// Login sync on iOS's WebKit: two engines with their own data stores ("devices") through the
/// folder transport. Fake cookies only; no iCloud.
@MainActor
final class LoginSyncTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("login-sync-\(UUID().uuidString)")
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private struct Device {
        let store: WKWebsiteDataStore
        let local: WebKitLocalStore
        let engine: LoginSyncEngine
    }

    private func device(_ name: String) async -> Device {
        let store = WKWebsiteDataStore.nonPersistent()
        let local = WebKitLocalStore(dataStore: store)
        local.startObserving()
        let transport = FolderTransport(folder: folder.appendingPathComponent("cloud"), secret: "test")
        transport.pollInterval = 0.2
        var options = LoginSyncEngine.Options(siteOf: { SiteOrigin.registrable($0) })
        options.observeDelay = 0.1
        options.sendDelay = 0.1
        let engine = LoginSyncEngine(transport: transport, local: local, stateURL: folder.appendingPathComponent("\(name).state"), options: options)
        await engine.start()
        return Device(store: store, local: local, engine: engine)
    }

    private func cookie(_ name: String, in device: Device) async -> HTTPCookie? {
        await device.local.allCookies().first { $0.name == name }
    }

    private func wait(_ seconds: Double = 10, _ condition: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    func testSignInStorageAndSignOut() async throws {
        let a = await device("a"), b = await device("b")
        let sid = HTTPCookie(properties: [.name: "sid", .value: "fake-1", .domain: ".example.com", .path: "/", .secure: "TRUE",
                                          HTTPCookiePropertyKey("HttpOnly"): "TRUE", .expires: Date().addingTimeInterval(86_400)])!
        await a.local.setCookies([sid])
        let arrived = await wait { await self.cookie("sid", in: b)?.value == "fake-1" }
        XCTAssertTrue(arrived, "a sign-in reaches the other device")
        let theirs = await cookie("sid", in: b)
        XCTAssertEqual(theirs?.isHTTPOnly, true)
        XCTAssertEqual(theirs?.isSecure, true)

        a.engine.observeStorage(origin: "https://app.example.com", items: ["token": "t"], firstInDocument: true)
        let stored = await wait { await b.local.readStorage(origin: "https://app.example.com")?["token"] == "t" }
        XCTAssertTrue(stored, "localStorage reaches the other device")

        let mine = await cookie("sid", in: a)
        await a.local.deleteCookies([try XCTUnwrap(mine)])
        let gone = await wait { await self.cookie("sid", in: b) == nil }
        XCTAssertTrue(gone, "a sign-out reaches the other device")
        a.engine.stop()
        b.engine.stop()
    }

    func testUnsignedBuildNeverTouchesCloudKit() {
        XCTAssertFalse(LoginSync.shared.isSupported)
        XCTAssertNil(LoginSync.shared.engine)
    }
}
