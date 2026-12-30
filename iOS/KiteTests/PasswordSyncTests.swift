import LoginSyncKit
import XCTest
@testable import Kite

/// Password sync on iOS: the app's PasswordStore (in-memory backend) with its sync glue, two
/// "devices" through the folder transport, and the wire format the Mac sends and expects (one
/// portable format). Fake logins only; no keychain, no iCloud.
@MainActor
final class PasswordSyncTests: XCTestCase {
    private var folder: URL!
    private var engines: [PasswordSyncEngine] = []
    private var keep: [AnyObject] = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("password-sync-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        engines.forEach { $0.stop() }
        engines = []
        keep = []
        try? FileManager.default.removeItem(at: folder)
    }

    private var cloud: URL { folder.appendingPathComponent("cloud") }

    private func device(_ name: String, seed: [(Login, String)] = []) async -> (store: PasswordStore, engine: PasswordSyncEngine, local: IOSPasswordSyncStore) {
        let store = PasswordStore(backend: MemoryBackend(), metaURL: nil)
        if !seed.isEmpty { await save(seed, in: store) }
        let local = IOSPasswordSyncStore(store: store)
        let transport = FolderTransport(folder: cloud, secret: "Passwords")
        transport.pollInterval = 0.2
        var options = PasswordSyncEngine.Options()
        options.sendDelay = 0.1
        let engine = PasswordSyncEngine(transport: transport, local: local, stateURL: folder.appendingPathComponent("\(name).state"),
                                        saltStore: MemorySaltStore(), options: options)
        local.engine = engine
        keep.append(local)
        engines.append(engine)
        await engine.start()
        return (store, engine, local)
    }

    private func login(_ origin: String, _ user: String) -> Login { Login(origin: SiteOrigin(string: origin)!, username: user) }

    private func save(_ entries: [(Login, String)], in store: PasswordStore) async {
        await withCheckedContinuation { continuation in store.save(entries) { _ in continuation.resume() } }
    }

    private func password(_ login: Login, in store: PasswordStore) async -> String? {
        await withCheckedContinuation { continuation in
            store.whenLoaded {
                guard store.logins.contains(login) else { continuation.resume(returning: nil); return }
                store.password(for: login) { continuation.resume(returning: $0) }
            }
        }
    }

    private func wait(_ seconds: Double = 10, _ condition: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    func testAddChangeDeleteAndNeverSaveBetweenTwoDevices() async {
        let a = await device("a"), b = await device("b")
        let anna = login("https://example.com", "anna")
        await save([(anna, "pass-1")], in: a.store)
        var arrived = await wait { await self.password(anna, in: b.store) == "pass-1" }
        XCTAssertTrue(arrived, "a saved login reaches the other device")

        await save([(anna, "pass-2")], in: b.store)
        arrived = await wait { await self.password(anna, in: a.store) == "pass-2" }
        XCTAssertTrue(arrived, "a changed password comes back")

        await withCheckedContinuation { continuation in a.store.delete(anna) { _ in continuation.resume() } }
        let gone = await wait { await self.password(anna, in: b.store) == nil }
        XCTAssertTrue(gone, "a deleted login goes away on the other device")

        a.store.setNeverSave("https://bank.example", true)
        let never = await wait { b.store.isNeverSaved(SiteOrigin(string: "https://bank.example")!) }
        XCTAssertTrue(never, "a \"never save\" site reaches the other device")
    }

    func testIncomingLoginUpdatesTheListLive() async {
        let a = await device("a"), b = await device("b")
        let changed = expectation(forNotification: .passwordsDidChange, object: nil) { _ in b.store.logins.contains(self.login("https://live.example", "liv")) }
        await save([(login("https://live.example", "liv"), "live-pass")], in: a.store)
        await fulfillment(of: [changed], timeout: 10)
    }

    func testFirstSyncMergesBothDevices() async {
        let a = await device("a", seed: [(login("https://one.example", "u1"), "p1"), (login("https://both.example", "same"), "older")])
        // B's copy of the shared login is newer.
        try? await Task.sleep(nanoseconds: 50_000_000)
        let b = await device("b", seed: [(login("https://two.example", "u2"), "p2"), (login("https://both.example", "same"), "newer")])
        let merged = await wait { a.store.logins.count == 3 && b.store.logins.count == 3 }
        XCTAssertTrue(merged, "both end with all three logins, nothing deleted")
        let shared = await password(login("https://both.example", "same"), in: a.store)
        XCTAssertEqual(shared, "newer", "the later change wins")
    }

    // MARK: The Mac's wire format

    /// Stands in for the Mac: sends a payload built by hand in the documented format, and
    /// collects what the iPhone sends.
    @MainActor private final class RawDevice: LoginSyncTransportDelegate {
        var outgoing: [String: SitePayload] = [:]
        var received: [SitePayload] = []
        func transport(_ transport: LoginSyncTransport, payloadFor site: String) async -> SitePayload? { outgoing[site] }
        func transport(_ transport: LoginSyncTransport, didSave payloads: [SitePayload]) {}
        func transport(_ transport: LoginSyncTransport, nothingToSendFor site: String) {}
        func transport(_ transport: LoginSyncTransport, received payloads: [SitePayload]) async { received += payloads }
        func transportRemoteDataWasDeleted(_ transport: LoginSyncTransport) {}
        func transportNeedsFullResend(_ transport: LoginSyncTransport) {}
        func transportStartsOver(_ transport: LoginSyncTransport) {}
        func transport(_ transport: LoginSyncTransport, statusChanged status: LoginSyncStatus) {}
        func transportWillSaveState(_ transport: LoginSyncTransport) -> @Sendable () -> Bool { { true } }
    }

    func testMacFormatEntryArrivesOnIOS() async throws {
        let phone = await device("phone")
        let raw = RawDevice()
        let transport = FolderTransport(folder: cloud, secret: "Passwords")
        transport.delegate = raw
        await transport.start()
        defer { transport.stop() }
        // What the Mac's PasswordSync sends for a login saved on https://example.com:8443 (the Mac's
        // SiteOrigin.string), username "Anna" (kept exactly), and the JSON keys o/u/p/c.
        let key = "p\u{1F}https://example.com:8443\u{1F}Anna"
        let value = Data(#"{"c":786000000,"o":"https:\/\/example.com:8443","p":"mac-pass","u":"Anna"}"#.utf8)
        let bucket = PasswordSyncKey.bucket(for: key)
        raw.outgoing[bucket] = SitePayload(site: bucket, entries: [key: SyncEntry(value: value, modified: Date())])
        transport.markChanged([bucket])
        await transport.sendChanges()
        let mac = login("https://example.com:8443", "Anna")
        let arrived = await wait { await self.password(mac, in: phone.store) == "mac-pass" }
        XCTAssertTrue(arrived, "a login in the Mac's format is saved on the iPhone under the same origin and username")
        XCTAssertEqual(phone.store.logins.first?.origin.port, 8443)

        // The reverse: the iPhone's save arrives in that same format.
        await save([(login("https://www.Shop.example", "bob"), "phone-pass")], in: phone.store)
        let sent = await wait {
            await transport.fetchChanges()
            return raw.received.contains { $0.entries.keys.contains("p\u{1F}https://www.shop.example\u{1F}bob") }
        }
        XCTAssertTrue(sent, "the iPhone sends the portable key: lowercase origin, default port left out, exact username")
        let entry = try XCTUnwrap(raw.received.compactMap { $0.entries["p\u{1F}https://www.shop.example\u{1F}bob"] }.last)
        let decoded = try XCTUnwrap(entry.value.flatMap(PortableLogin.decode))
        XCTAssertEqual(decoded.origin, "https://www.shop.example")
        XCTAssertEqual(decoded.username, "bob")
        XCTAssertEqual(decoded.password, "phone-pass")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(entry.value)) as? [String: Any])
        XCTAssertEqual(Set(json.keys).subtracting(["c"]), ["o", "u", "p"], "the same JSON keys the Mac reads")
    }

    func testDeletionFromTheMacIsNotSentBackAndDoesNotResurrect() async {
        let a = await device("a"), b = await device("b")
        let old = login("https://old.example", "ben")
        await save([(old, "old-pass")], in: a.store)
        _ = await wait { await self.password(old, in: b.store) == "old-pass" }
        await withCheckedContinuation { continuation in b.store.delete(old) { _ in continuation.resume() } }
        let gone = await wait { await self.password(old, in: a.store) == nil }
        XCTAssertTrue(gone)
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        let stillGone = await password(old, in: a.store) == nil
        let stillGoneB = await password(old, in: b.store) == nil
        XCTAssertTrue(stillGone && stillGoneB, "the deleted login stays deleted on both")
    }

    /// Passwords switched off, a login deleted on this device, switched on again in the same
    /// session: the deletion stays here (turning on is a first sync), the login comes back.
    func testDeletionWhileSwitchedOffIsNotSent() async {
        let a = await device("a"), b = await device("b")
        let kay = login("https://kept.example", "kay")
        await save([(kay, "kay-pass")], in: a.store)
        let arrived = await wait { await self.password(kay, in: b.store) == "kay-pass" }
        XCTAssertTrue(arrived)
        // What PasswordSync.enabled = false does, then the user deletes the login.
        a.local.isOn = { false }
        a.engine.eraseLocalState()
        await withCheckedContinuation { continuation in a.store.delete(kay) { _ in continuation.resume() } }
        // On again.
        a.local.isOn = { true }
        await a.engine.start()
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        let kept = await password(kay, in: b.store)
        XCTAssertEqual(kept, "kay-pass", "the deletion made while off doesn't reach the other device")
        let back = await wait { await self.password(kay, in: a.store) == "kay-pass" }
        XCTAssertTrue(back, "the first sync brings the login back")
    }

    func testUnsignedBuildDoesNotSyncPasswords() {
        XCTAssertFalse(PasswordSync.shared.isSupported)
        XCTAssertNil(PasswordSync.shared.engine)
    }
}
