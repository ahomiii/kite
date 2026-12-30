import CloudKit
import LoginSyncKit
import WebKit
import XCTest
@testable import Kite

/// Bugs fixed around the app's own password sync: its switch, Remove Synced Data, what
/// Settings hears. The app counts as signed for iCloud, and its engines get a folder instead
/// of iCloud and the in-memory password store.
@MainActor
final class RegressionPasswordSyncTests: RegressionWindowTestCase {
    private var folder: URL!
    private var other: PasswordSyncEngine?
    private var keep: [AnyObject] = []
    private var prefs: [String: Any?] = [:]
    private let stubs = MethodStubs()
    private var sync: PasswordSync { .shared }

    override func setUp() async throws {
        try await super.setUp()
        folder = temporaryFolder()
        for key in [LoginSync.prefKey, PasswordSync.prefKey] {
            prefs[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        typealias Original = @convention(c) (Bundle, Selector, NSString) -> AnyObject?
        var original: Original?
        let info: @convention(block) (Bundle, NSString) -> AnyObject? = { bundle, key in
            key == "KiteLoginSync" ? "YES" as NSString : original?(bundle, NSSelectorFromString("objectForInfoDictionaryKey:"), key)
        }
        original = unsafeBitCast(try stubs.replace(Bundle.self, "objectForInfoDictionaryKey:", with: info), to: Original.self)
        XCTAssertTrue(sync.isSupported)
        XCTAssertNil(sync.engine)
    }

    override func tearDown() async throws {
        other?.stop()
        try Look.store(nil as PasswordSyncEngine?, in: "engine", of: PasswordSync.shared)
        try Look.store(nil as LoginSyncEngine?, in: "engine", of: LoginSync.shared)
        stubs.restore()
        keep = []
        for (key, value) in prefs { UserDefaults.standard.set(value, forKey: key) }
        for login in PasswordStore.shared.logins where login.origin.host == "sync.example" {
            await withCheckedContinuation { done in PasswordStore.shared.delete(login) { _ in done.resume() } }
        }
        try? FileManager.default.removeItem(at: folder)
        try await super.tearDown()
    }

    private func zone(_ name: String) -> URL { folder.appendingPathComponent(name) }

    private func records(_ zone: String = PasswordSync.zoneName) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: self.zone(zone).path)) ?? []).filter { $0.hasSuffix(".rec") }
    }

    private func save(_ user: String, in store: PasswordStore) async throws {
        let login = Login(origin: try XCTUnwrap(SiteOrigin(string: "https://sync.example")), username: user)
        await withCheckedContinuation { done in store.save([(login, "pw-\(user)")]) { _ in done.resume() } }
    }

    private func engine(for store: PasswordStore) -> PasswordSyncEngine {
        let local = IOSPasswordSyncStore(store: store)
        let transport = FolderTransport(folder: zone(PasswordSync.zoneName), secret: PasswordSync.zoneName)
        transport.pollInterval = 0.1
        var options = PasswordSyncEngine.Options()
        options.sendDelay = 0.05
        let engine = PasswordSyncEngine(transport: transport, local: local, stateURL: nil, saltStore: MemorySaltStore(), options: options)
        local.engine = engine
        keep.append(local)
        return engine
    }

    /// Remove Synced Data left the passwords in iCloud.
    func testRemoveSyncedDataTakesThePasswordsToo() async throws {
        try Look.store(engine(for: .shared) as PasswordSyncEngine?, in: "engine", of: PasswordSync.shared)
        let logins = LoginSyncEngine(transport: FolderTransport(folder: zone("Logins"), secret: "Logins"),
                                     local: WebKitLocalStore(dataStore: .nonPersistent()), stateURL: nil,
                                     options: .init(siteOf: { SiteOrigin.registrable($0) }))
        try Look.store(logins as LoginSyncEngine?, in: "engine", of: LoginSync.shared)
        let device = PasswordStore(backend: MemoryBackend(), metaURL: nil)
        try await save("other", in: device)
        let other = engine(for: device)
        self.other = other
        await other.start()
        let sent = await TestBrowser.wait(timeout: 10) { !self.records().isEmpty }
        XCTAssertTrue(sent, "another device's passwords are there")

        // Settings > iCloud Sync > Remove Synced Data from iCloud > Remove.
        let controller = UIViewController()
        try host(controller, size: Self.phoneSize)
        let state = LoginSync.SettingsState(supported: true, enabled: true, status: .synced(Date()))
        for row in LoginSync.pageSections(state).flatMap(\.rows) {
            if case .action("Remove Synced Data from iCloud", _, _, let run) = row { run(controller) }
        }
        let alert = try XCTUnwrap(controller.presentedViewController as? UIAlertController)
        let remove = try XCTUnwrap(alert.actions.first { $0.style == .destructive })
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        unsafeBitCast(try XCTUnwrap(remove.value(forKey: "handler")) as AnyObject, to: Handler.self)(remove)
        let told = await TestBrowser.wait(timeout: 10) { other.wasRemovedRemotely }
        XCTAssertTrue(told, "the other device stops")
        XCTAssertEqual(records(), [])
    }

    /// Removed passwords went straight back up: sync was still on.
    func testRemovingTheSyncedPasswordsTurnsTheirSyncOff() async throws {
        let engine = engine(for: .shared)
        try Look.store(engine as PasswordSyncEngine?, in: "engine", of: PasswordSync.shared)
        try await save("here", in: .shared)
        XCTAssertTrue(sync.enabled)
        sync.apply()
        let sent = await TestBrowser.wait(timeout: 15) { !self.records().isEmpty }
        XCTAssertTrue(sent)
        try await sync.removeRemoteData()
        XCTAssertEqual(records(), [])
        sync.apply()   // what the next launch does, or a change of login sync
        await spin(0.4)
        XCTAssertFalse(sync.enabled)
        XCTAssertFalse(engine.isRunning)
        XCTAssertEqual(records(), [], "nothing goes back up")
    }

    /// The Passwords switch and its status in an open Settings went stale: password sync told
    /// nobody that it changed.
    func testSettingsHearsWhatPasswordSyncDoes() async throws {
        // The app's own engine, on a container that is never asked anything (the engine counts
        // as started, so it doesn't connect).
        let container = try XCTUnwrap(class_createInstance(CKContainer.self, 0) as AnyObject?)
        _ = Unmanaged.passRetained(container)
        let make: @convention(block) (AnyClass, NSString) -> AnyObject = { _, _ in container }
        try stubs.replace(CKContainer.self, "containerWithIdentifier:", isClassMethod: true, with: make)
        sync.apply()
        let engine = try XCTUnwrap(sync.engine)
        try Look.store(true, in: "isRunning", of: engine)

        var heard: [Bool] = []
        let token = NotificationCenter.default.addObserver(forName: SettingsRegistry.didChange, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { heard.append(PasswordSync.shared.enabled) }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        engine.onStatusChange?(.syncing)
        XCTAssertEqual(heard, [true], "a new status")
        engine.onRemoteRemoved?()   // another device removed the synced passwords
        XCTAssertEqual(heard, [true, false], "the switch is off now")
    }
}
