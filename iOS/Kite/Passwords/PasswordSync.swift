import Foundation
import LoginSyncKit
import UIKit

/// Password sync with iCloud (docs/login-sync.md, Passwords): the same engine as the Mac app
/// (`LoginSyncKit.PasswordSyncEngine`), in the zone "Passwords", which the Mac's default profile
/// uses too. On by default whenever login sync is on. This app's keychain items are read without
/// a prompt (Face ID guards filling and showing, not Kite itself), so a first sync just runs.
/// Private tabs never save a login, so they send nothing.
@MainActor
final class PasswordSync {
    static let shared = PasswordSync()
    static let prefKey = "passwordSync"
    /// Also the Mac's default profile's.
    static let zoneName = "Passwords"

    private(set) var engine: PasswordSyncEngine?
    private var store: IOSPasswordSyncStore?
    private var lastFetch = Date.distantPast
    private var scanTask: DispatchWorkItem?

    var isSupported: Bool { LoginSync.shared.isSupported }

    /// The switch, under Sync Logins: on unless the user turned it off.
    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.prefKey) == nil || UserDefaults.standard.bool(forKey: Self.prefKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.prefKey)
            // Off: what this device recorded is forgotten, so turning it on again is a first sync:
            // it adds what either side lacks, and changes made here while off (deletions too)
            // aren't sent. Deletions other devices sent before still apply to older copies here.
            // Nothing is removed from the keychain or iCloud.
            if !newValue { engine?.eraseLocalState() }
            if newValue, wantsToRun { (makeEngine().transport as? CloudKitTransport)?.adoptCurrentAccount() }
            apply()
        }
    }

    private var wantsToRun: Bool { isSupported && LoginSync.shared.enabled && enabled }

    /// Settings ▸ iCloud Sync ▸ Remove Synced Data (LoginSync): the passwords' zone goes too,
    /// whether or not this device syncs passwords (another may). The keychain keeps every login.
    func removeRemoteData() async throws {
        guard isSupported else { return }
        try await makeEngine().removeRemoteData()
        UserDefaults.standard.set(false, forKey: Self.prefKey)
    }

    // MARK: Lifecycle

    /// LoginSync.install (supported builds only); the engine starts after launch.
    static func install() {
        AppLifecycle.shared.onWillEnterForeground { shared.fetch() }
        NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { shared.fetch() }
        }
        AppLifecycle.shared.onDidEnterBackground { shared.leaveForeground() }
        NotificationCenter.default.addObserver(forName: .passwordsDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { shared.scheduleScan() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { MainActor.assumeIsolated { shared.apply() } }
    }

    /// Login sync or the switch changed.
    func apply() {
        guard isSupported else { return }
        if wantsToRun {
            let engine = makeEngine()
            guard !engine.isRunning else { return }
            UIApplication.shared.registerForRemoteNotifications()
            Task { await engine.start() }
        } else {
            engine?.stop()
        }
    }

    private func makeEngine() -> PasswordSyncEngine {
        if let engine { return engine }
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LoginSync", isDirectory: true)
        let store = IOSPasswordSyncStore(store: .shared)
        // The app's hooks record changes only while the switch is on.
        store.isOn = { PasswordSync.shared.enabled }
        // The state file's key: in the keychain, this device only (UI test runs keep it in memory).
        let salts: PasswordSyncSaltStore = BrowserData.isUITestRun ? MemorySaltStore() : KeychainSaltStore()
        let engine = PasswordSyncEngine(transport: CloudKitTransport(zoneName: Self.zoneName, stateURL: folder.appendingPathComponent("Passwords.cloudkit")),
                                        local: store, stateURL: folder.appendingPathComponent("Passwords.state"), saltStore: salts)
        store.engine = engine
        engine.onStatusChange = { _ in NotificationCenter.default.post(name: SettingsRegistry.didChange, object: nil) }
        engine.onApplied = { _ in PasswordManager.shared.refreshBar() }
        engine.onRemoteRemoved = {
            // Removed from iCloud (on any device): off here too, until the user turns it on again.
            // Set directly, not through `enabled`, so the status still says why.
            UserDefaults.standard.set(false, forKey: Self.prefKey)
            NotificationCenter.default.post(name: SettingsRegistry.didChange, object: nil)
        }
        self.store = store
        self.engine = engine
        return engine
    }

    private func fetch() {
        guard let engine, engine.isRunning, Date().timeIntervalSince(lastFetch) > 10 else { apply(); return }
        lastFetch = Date()
        Task { await engine.fetch() }
    }

    /// AppDelegate (through LoginSync): a CloudKit push for the passwords' zone.
    static func didReceiveRemoteNotification() async {
        guard let engine = shared.engine, engine.isRunning else { return }
        await engine.fetch()
    }

    /// What changed goes out before iOS suspends the app.
    private func leaveForeground() {
        guard let engine, engine.isRunning else { return }
        var task = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        task = UIApplication.shared.beginBackgroundTask(expirationHandler: end)
        Task {
            await engine.flush()
            engine.persistNow()
            end()
        }
    }

    /// Something changed in the store (a CSV import, a change the hooks didn't see): compared
    /// shortly after. Reading this app's own items needs no prompt.
    private func scheduleScan() {
        guard let engine, engine.isRunning else { return }
        scanTask?.cancel()
        let task = DispatchWorkItem { MainActor.assumeIsolated { _ = Task { await PasswordSync.shared.engine?.scan() } } }
        scanTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: task)
    }

    var statusText: String {
        guard isSupported else { return "Needs a signed build" }
        if engine?.wasRemovedRemotely == true { return LoginSyncStatus.removedRemotely.text() }
        guard LoginSync.shared.enabled, enabled else { return "Off" }
        return (engine?.status ?? .starting).text()
    }

    // MARK: PasswordStore hooks

    /// The store saved these logins: they go out from memory. Only while the switch is on (the
    /// engine of a switched-off device would otherwise send them once it is on again). A password
    /// too long to sync (`PasswordSyncKey.maxPasswordBytes`) stays on this device.
    static func didSave(_ store: PasswordStore, _ entries: [(Login, String)], replacing old: Login?) {
        guard let engine = IOSPasswordSyncStore.engine(for: store) else { return }
        engine.localSaved(entries.map { (IOSPasswordSyncStore.saved($0.0), $0.1) })
        if let old, !entries.contains(where: { $0.0 == old }) { engine.localDeleted([IOSPasswordSyncStore.saved(old)]) }
    }

    /// The user deleted a login: the deletion reaches the other devices.
    static func didDelete(_ store: PasswordStore, _ login: Login) {
        IOSPasswordSyncStore.engine(for: store)?.localDeleted([IOSPasswordSyncStore.saved(login)])
    }

    static func didSetNeverSave(_ store: PasswordStore, _ origin: String, _ never: Bool) {
        IOSPasswordSyncStore.engine(for: store)?.localNeverSave(origin, never)
    }
}

/// A PasswordStore as password sync sees it (the app's, or a test's in-memory one).
@MainActor
final class IOSPasswordSyncStore: PasswordSyncLocalStore {
    let store: PasswordStore
    weak var engine: PasswordSyncEngine? {
        didSet { Self.registry[ObjectIdentifier(store)] = Weak(self) }
    }
    /// Whether the store's change hooks reach the engine (the app's: the Passwords switch).
    var isOn: () -> Bool = { true }

    private final class Weak { weak var value: IOSPasswordSyncStore?; init(_ value: IOSPasswordSyncStore) { self.value = value } }
    private static var registry: [ObjectIdentifier: Weak] = [:]

    /// The engine syncing `store`, if any and on (the store's change hooks go to it).
    static func engine(for store: PasswordStore) -> PasswordSyncEngine? {
        guard let local = registry[ObjectIdentifier(store)]?.value, local.isOn() else { return nil }
        return local.engine
    }

    init(store: PasswordStore) { self.store = store }

    static func saved(_ login: Login) -> SavedLogin {
        SavedLogin(origin: login.origin.string, username: login.username, created: login.created, modified: login.modified)
    }

    private static func login(_ origin: String, _ username: String) -> Login? {
        // Only origins this app would have saved itself, in the same spelling (the portable key).
        guard let site = SiteOrigin(string: origin), site.string == origin else { return nil }
        return Login(origin: site, username: username)
    }

    func savedLogins() async -> [SavedLogin]? {
        await withCheckedContinuation { continuation in
            store.whenLoaded { continuation.resume(returning: self.store.loaded ? self.store.logins.map(Self.saved) : nil) }
        }
    }

    func passwords(for logins: [SavedLogin]) async -> [String: String] {
        let wanted = logins.compactMap { Self.login($0.origin, $0.username) }
        return await withCheckedContinuation { continuation in
            store.passwords(for: wanted) { found in
                continuation.resume(returning: Dictionary(found.map { (Self.saved($0.key).key, $0.value) }, uniquingKeysWith: { a, _ in a }))
            }
        }
    }

    /// The store's own save and delete: their change hooks reach the engine, which knows these
    /// writes are another device's (no loop).
    func apply(saving: [PortableLogin], deleting: [SavedLogin]) async -> Set<String> {
        let saves = saving.compactMap { item in Self.login(item.origin, item.username).map { ($0, item.password) } }
        var done: Set<String> = []
        if !saves.isEmpty {
            let ok = await withCheckedContinuation { continuation in store.save(saves) { continuation.resume(returning: $0) } }
            if ok {
                done.formUnion(saves.map { Self.saved($0.0).key })
            } else {
                // Some failed: only what the keychain really holds now counts.
                let held = await passwords(for: saves.map { Self.saved($0.0) })
                for (login, password) in saves where held[Self.saved(login).key] == password { done.insert(Self.saved(login).key) }
            }
        }
        for item in deleting {
            guard let login = Self.login(item.origin, item.username) else { continue }
            let ok = await withCheckedContinuation { continuation in store.delete(login) { continuation.resume(returning: $0) } }
            if ok { done.insert(item.key) }
        }
        return done
    }

    var neverSaveOrigins: [String] { store.neverSaved }

    func setNeverSave(_ origin: String, _ never: Bool) {
        guard SiteOrigin(string: origin)?.string == origin else { return }
        store.setNeverSave(origin, never)
    }
}
