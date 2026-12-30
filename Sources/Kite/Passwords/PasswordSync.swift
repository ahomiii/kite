import AppKit
import CloudKit
@preconcurrency import LocalAuthentication
import LoginSyncKit
import os

/// Password sync with iCloud (docs/login-sync.md, Passwords): saved logins and the "never save"
/// sites stay the same on this Mac and Kite on the user's other devices, through login sync's
/// CloudKit transport in a zone of its own ("Passwords", also the iPhone's), end-to-end encrypted.
///
/// The Mac's protected logins need Touch ID to be read (docs/passwords.md, Storage), so:
/// * a login saved, changed or deleted while Kite runs is sent from memory at that moment
///   (PasswordStore's hooks), without a prompt;
/// * turning password sync on asks for Touch ID once, and that one authenticated context reads
///   the logins already stored, for that first sync only;
/// * logins changed here that couldn't be read (saved while sync was off, copied from older
///   items) wait until the user sends them with Touch ID (Settings ▸ Sync);
/// * other devices' changes are written without a prompt (`PasswordStore.applySynced`).
///
/// It runs in the default profile only: the keychain holds one set of logins for every profile.
/// Never in test or benchmark runs (except a test transport), headless agent runs, or when
/// login sync is off. Private windows and agents' tabs never save a login, so they send nothing.
@MainActor
final class PasswordSync {
    static let shared = PasswordSync()
    static let prefKey = "passwordSync"
    private static let logger = Logger(subsystem: "com.arturberkovics.kite", category: "PasswordSync")

    private(set) var engine: PasswordSyncEngine?
    private let store = MacPasswordSyncStore()
    private var observer: NSObjectProtocol?
    private var scanTask: DispatchWorkItem?
    private var lastActivationFetch = Date.distantPast
    #if DEBUG
    /// Self-test: Touch ID refused.
    static var testDeniesTouchID = false
    private(set) var authorizations = 0
    #endif

    // MARK: Where it runs

    /// The keychain is shared by all profiles: only the default profile's process syncs it
    /// (zone "Passwords", the iPhone's too).
    var isDefaultProfile: Bool { ProfileContext.id == nil }

    var isAvailable: Bool { LoginSync.shared.isEligibleProcess && LoginSync.shared.isSupported && (isDefaultProfile || LoginSync.isTestRun) }

    /// The switch: off until the user turns it on (that asks for Touch ID). Remembered.
    var isOn: Bool { UserDefaults.standard.bool(forKey: Self.prefKey) }

    /// Syncing now: available, login sync on, the switch on.
    private var wantsToRun: Bool { isAvailable && LoginSync.shared.enabled && isOn && !AgentHeadless.isHidden }

    static var zoneName: String {
        #if DEBUG
        if let testZone = LoginSync.testZone { return testZone + "-Passwords" }
        #endif
        return "Passwords"
    }

    private var folder: URL { AppPaths.support.appendingPathComponent("LoginSync", isDirectory: true) }

    private func makeEngine() -> PasswordSyncEngine {
        if let engine { return engine }
        let zone = Self.zoneName
        let transport: LoginSyncTransport
        #if DEBUG
        if let testFolder = LoginSync.testFolder {
            let root = URL(fileURLWithPath: (testFolder as NSString).expandingTildeInPath, isDirectory: true)
            transport = FolderTransport(folder: root.appendingPathComponent("passwords", isDirectory: true), secret: zone)
        } else {
            transport = CloudKitTransport(zoneName: zone, stateURL: folder.appendingPathComponent(zone + ".cloudkit"))
        }
        #else
        transport = CloudKitTransport(zoneName: zone, stateURL: folder.appendingPathComponent(zone + ".cloudkit"))
        #endif
        var options = PasswordSyncEngine.Options()
        #if DEBUG
        if LoginSync.isTestRun { options.sendDelay = 0.4 }
        #endif
        // The state file's key lives in the keychain (this Mac only, no prompt). Test runs and the
        // memory store must not touch the real keychain: they keep it in memory.
        let salts: PasswordSyncSaltStore = transport is CloudKitTransport && !LoginSync.isTestRun && !PasswordStore.shared.isMemory
            ? KeychainSaltStore(accessGroup: KeychainBackend.signedAccessGroup) : MemorySaltStore()
        let engine = PasswordSyncEngine(transport: transport, local: store, stateURL: folder.appendingPathComponent(zone + ".state"),
                                        saltStore: salts, options: options)
        engine.onStatusChange = { _ in NotificationCenter.default.post(name: LoginSync.didChange, object: nil) }
        engine.onRemoteRemoved = {
            // Removed from iCloud on another device: off here too, until the user turns it on.
            UserDefaults.standard.set(false, forKey: Self.prefKey)
            NotificationCenter.default.post(name: LoginSync.didChange, object: nil)
        }
        let log: (String) -> Void = { message in
            Self.logger.info("\(message, privacy: .private)")
            if LoginSync.isTestRun { print("  log P: \(message)"); fflush(stdout) }
        }
        engine.log = log
        (transport as? CloudKitTransport)?.log = log
        self.engine = engine
        return engine
    }

    // MARK: Lifecycle

    /// LoginSync.didFinishLaunching (after launch, off the first-paint path).
    func didFinishLaunching() {
        guard isAvailable, observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: .passwordsDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PasswordSync.shared.scheduleScan() }
        }
        apply()
    }

    /// Login sync or the switch changed.
    func apply() {
        guard isAvailable else { return }
        if wantsToRun { start(authorization: nil) } else { engine?.stop() }
        NotificationCenter.default.post(name: LoginSync.didChange, object: nil)
    }

    /// `authorization`: the user's Touch ID for this sync, used for its reads, then dropped.
    private func start(authorization: Authorization?) {
        let engine = makeEngine()
        guard !engine.isRunning else {
            if let authorization { Task { await sendWaiting(with: authorization) } }
            return
        }
        store.authorization = authorization
        if engine.transport is CloudKitTransport, !LoginSync.isTestRun || !AppDelegate.isBackground {
            NSApp.registerForRemoteNotifications()
        }
        Task {
            await engine.start()
            if self.store.authorization === authorization { self.store.endAuthorization() }
            NotificationCenter.default.post(name: LoginSync.didChange, object: nil)
        }
    }

    private func sendWaiting(with authorization: Authorization) async {
        guard let engine, engine.isRunning else { return }
        store.authorization = authorization
        await engine.scan()
        store.endAuthorization()
        await engine.flush()
        NotificationCenter.default.post(name: LoginSync.didChange, object: nil)
    }

    func appDidBecomeActive() {
        guard let engine, engine.isRunning, Date().timeIntervalSince(lastActivationFetch) > 10 else { if wantsToRun { apply() }; return }
        lastActivationFetch = Date()
        Task { await engine.fetch() }
    }

    /// A CloudKit push for the passwords' zone.
    func didReceiveRemoteNotification() {
        guard let engine, engine.isRunning else { return }
        Task { await engine.fetch() }
    }

    /// Something changed in the store that the hooks may not have seen (another profile's save,
    /// older items copied): compared shortly after; nothing is read without Touch ID.
    private func scheduleScan() {
        guard let engine, engine.isRunning else { return }
        scanTask?.cancel()
        let task = DispatchWorkItem { MainActor.assumeIsolated { _ = Task { await PasswordSync.shared.engine?.scan() } } }
        scanTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: task)
    }

    // MARK: PasswordStore hooks

    /// Saved or changed while Kite runs: the passwords go out from memory. Recorded whenever the
    /// switch is on (also while login sync is paused, sent once it runs), never otherwise. A
    /// password too long to sync (`PasswordSyncKey.maxPasswordBytes`) stays on this Mac.
    func localSaved(_ entries: [(Login, String)]) {
        guard !entries.isEmpty, isOn, isAvailable else { return }
        makeEngine().localSaved(entries.map { (MacPasswordSyncStore.saved($0.0), $0.1) })
    }

    func localDeleted(_ logins: [Login]) {
        guard !logins.isEmpty, isOn, isAvailable else { return }
        makeEngine().localDeleted(logins.map(MacPasswordSyncStore.saved))
    }

    func localNeverSave(_ origin: String, _ never: Bool) {
        guard isOn, isAvailable, !store.isApplying else { return }
        makeEngine().localNeverSave(origin, never)
    }

    // MARK: Settings

    /// One authenticated context for one sync. In isolated test runs Touch ID isn't shown:
    /// `authenticateLogin` answers for the memory store.
    final class Authorization {
        let context: LAContext?
        init(_ context: LAContext?) { self.context = context }
    }

    private func authorize(_ reason: String, done: @escaping @MainActor (Authorization?) -> Void) {
        #if DEBUG
        authorizations += 1
        if Self.testDeniesTouchID { done(nil); return }
        #endif
        PasswordManager.shared.authenticateLogin(reason) { ok, context in done(ok ? Authorization(context) : nil) }
    }

    var statusText: String {
        if !LoginSync.shared.isEligibleProcess { return "Not available in test runs" }
        if !LoginSync.shared.isSupported { return "Needs a copy of Kite signed for iCloud" }
        if !isDefaultProfile && !LoginSync.isTestRun { return "Saved passwords belong to every profile: they sync from the default profile" }
        if let engine, engine.wasRemovedRemotely || engine.status == .removedRemotely { return LoginSyncStatus.removedRemotely.text() }
        guard isOn, LoginSync.shared.enabled else { return "Off. Turning it on asks for Touch ID once, to send the passwords saved on this Mac" }
        if AgentHeadless.isHidden { return "Starts when you open Kite" }
        return (engine?.status ?? .starting).text()
    }

    func settingsJSON() -> [String: Any] {
        var out: [String: Any] = [
            "enabled": isOn,
            "available": isAvailable,
            "status": statusText,
            "waiting": engine?.isRunning == true ? engine?.waitingCount ?? 0 : 0,
        ]
        if let date = engine?.lastSync { out["lastSync"] = date.timeIntervalSince1970 * 1000 }
        return out
    }

    /// `loginSync.passwords*` commands of kite://settings (LoginSync.handle).
    func handle(_ command: String, _ args: [String: Any], reply: @escaping @MainActor (Any?, String?) -> Void) {
        switch command {
        case "loginSync.passwords":
            let on = args["enabled"] as? Bool ?? false
            guard on else {
                // Off: what this Mac recorded is forgotten, so turning it on again is a first sync:
                // it adds what either side lacks, and changes made here while off (deletions too)
                // aren't sent. Deletions other devices sent before still apply to older copies here.
                // Nothing is removed from the keychain or iCloud.
                UserDefaults.standard.set(false, forKey: Self.prefKey)
                engine?.eraseLocalState()
                apply()
                reply(settingsJSON(), nil)
                return
            }
            guard isAvailable else { reply(["error": statusText], nil); return }
            guard LoginSync.shared.enabled else { reply(["error": "Turn on Sync logins with iCloud first."], nil); return }
            authorize("send your saved passwords to iCloud") { authorization in
                guard let authorization else {
                    reply(["error": "Touch ID didn’t confirm it: password sync stays off."], nil)
                    return
                }
                UserDefaults.standard.set(true, forKey: Self.prefKey)
                // Turned on by the user: with the iCloud account signed in now.
                (self.makeEngine().transport as? CloudKitTransport)?.adoptCurrentAccount()
                self.start(authorization: authorization)
                NotificationCenter.default.post(name: LoginSync.didChange, object: nil)
                reply(self.settingsJSON(), nil)
            }
        case "loginSync.passwords.send":
            guard let engine, engine.isRunning else { reply(["error": "Password sync is off."], nil); return }
            authorize("send your saved passwords to iCloud") { authorization in
                guard let authorization else { reply(["error": "Touch ID didn’t confirm it: nothing was sent."], nil); return }
                Task {
                    await self.sendWaiting(with: authorization)
                    reply(self.settingsJSON(), nil)
                }
            }
        default:
            reply(nil, "unknown command")
        }
    }

    /// Remove synced data from iCloud (LoginSync): the passwords' zone goes too, whether or not
    /// this Mac syncs passwords (another device may), from any profile: another profile doesn't
    /// sync passwords, but the zone belongs to the iCloud account. Nothing is removed from the keychain.
    func removeRemoteData() async throws {
        guard LoginSync.shared.isEligibleProcess, LoginSync.shared.isSupported else { return }
        if isAvailable {
            try await makeEngine().removeRemoteData()
        } else {
            // No engine here (its state belongs to the default profile): only the zone goes.
            try await CloudKitTransport(zoneName: Self.zoneName, stateURL: nil).deleteAll()
        }
        UserDefaults.standard.set(false, forKey: Self.prefKey)
    }

    func flushAndPersist() {
        engine?.persistNow()
    }

    /// Kite quits: changes recorded here that aren't in iCloud yet go out now, from memory (no
    /// Touch ID: what would need a read waits as before), for at most 3 s; then the state is
    /// saved. Returns false when there is nothing to wait for (`done` isn't called then).
    func flushBeforeQuit(_ done: @escaping @MainActor () -> Void) -> Bool {
        guard let engine else { return false }
        guard engine.isRunning, engine.hasChangesToSend else { engine.persistNow(); return false }
        var finished = false
        let finish = {
            guard !finished else { return }
            finished = true
            engine.persistNow()
            done()
        }
        Task { await engine.flush(); finish() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { MainActor.assumeIsolated { finish() } }
        return true
    }
}

/// The Mac's PasswordStore as password sync sees it.
@MainActor
final class MacPasswordSyncStore: PasswordSyncLocalStore {
    /// The Touch ID the user just gave: every read of this one sync uses it. Dropped right after.
    var authorization: PasswordSync.Authorization?
    /// Writing another device's "never save" change: the store's hook for it is no news.
    private(set) var isApplying = false
    #if DEBUG
    /// Self-test: the memory store acts like Touch ID items (nothing is read without authorization).
    static let testNeedsTouchID = LaunchArguments.bool("KitePasswordSyncNeedsTouchID")
    #endif

    private var store: PasswordStore { .shared }

    static func saved(_ login: Login) -> SavedLogin {
        SavedLogin(origin: login.origin.string, username: login.username, created: login.created, modified: login.modified)
    }

    func endAuthorization() {
        authorization?.context?.invalidate()
        authorization = nil
    }

    /// Protected items can't be read without Touch ID: without the user's authorization nothing
    /// is even tried, so no read can ever show a prompt.
    private var needsAuthorization: Bool {
        #if DEBUG
        if Self.testNeedsTouchID { return true }
        #endif
        return !store.isMemory
    }

    func savedLogins() async -> [SavedLogin]? {
        await withCheckedContinuation { continuation in
            store.whenLoaded { continuation.resume(returning: self.store.loaded ? self.store.logins.map(Self.saved) : nil) }
        }
    }

    func passwords(for logins: [SavedLogin]) async -> [String: String] {
        guard authorization != nil || !needsAuthorization else { return [:] }
        let wanted = logins.compactMap { login in SiteOrigin(string: login.origin).map { Login(origin: $0, username: login.username) } }
        let context = authorization?.context
        return await withCheckedContinuation { continuation in
            store.passwords(for: wanted, context: context) { found in
                var out: [String: String] = [:]
                for (login, password) in found { out[Self.saved(login).key] = password }
                continuation.resume(returning: out)
            }
        }
    }

    func apply(saving: [PortableLogin], deleting: [SavedLogin]) async -> Set<String> {
        let saves = saving.compactMap { login in
            SiteOrigin(string: login.origin).flatMap { $0.string == login.origin ? (Login(origin: $0, username: login.username), login.password) : nil }
        }
        let deletes = deleting.compactMap { login in
            SiteOrigin(string: login.origin).flatMap { $0.string == login.origin ? Login(origin: $0, username: login.username) : nil }
        }
        guard !saves.isEmpty || !deletes.isEmpty else { return [] }
        // applySynced calls no hooks: these writes never come back as this Mac's changes.
        return await withCheckedContinuation { continuation in
            store.applySynced(saving: saves, deleting: deletes) { done in
                continuation.resume(returning: Set(done.map { Self.saved($0).key }))
            }
        }
    }

    var neverSaveOrigins: [String] { store.neverSaved }

    func setNeverSave(_ origin: String, _ never: Bool) {
        guard SiteOrigin(string: origin)?.string == origin else { return }
        isApplying = true
        store.setNeverSave(origin, never)
        isApplying = false
    }
}
