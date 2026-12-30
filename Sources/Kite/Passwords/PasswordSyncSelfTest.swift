#if DEBUG
import AppKit
import LoginSyncKit

/// Debug-only end-to-end check of password sync without iCloud: this Kite is device A (its real
/// PasswordStore with the in-memory backend, PasswordSync, the settings commands), and the test
/// makes device B (a second engine with its own in-memory store, the iPhone's role). Both sync
/// through the folder transport. `-KitePasswordSyncNeedsTouchID` makes the memory store act like
/// the protected keychain: nothing is read without the user's Touch ID. Fake logins only.
///
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -KitePasswordStore memory -agentAPIEnabled NO \
///        -KiteLoginSyncFolder <dir>/cloud -KitePasswordSyncNeedsTouchID YES -KitePasswordSyncSelfTest YES
///
/// Prints "PASSWORD SYNC SELFTEST: n passed, m failed" and quits.
@MainActor
enum PasswordSyncSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KitePasswordSyncSelfTest") else { return }
        guard PasswordStore.shared.isMemory, LoginSync.testFolder != nil, AppPaths.isOverridden else {
            print("PASSWORD SYNC SELFTEST: needs -KitePasswordStore memory, -KiteLoginSyncFolder and -KiteDataDir")
            exit(2)
        }
        SessionStore.shared.windowsProvider = nil
        let runner = Runner()
        DispatchQueue.main.asyncAfter(deadline: .now() + 180) {
            print("  FAIL timed out")
            print("PASSWORD SYNC SELFTEST: \(runner.passed) passed, \(runner.failed + 1) failed")
            fflush(stdout)
            exit(1)
        }
        Task { @MainActor in
            await runner.run()
            print("PASSWORD SYNC SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    /// Device B's store (the iPhone's role): logins in memory.
    @MainActor final class OtherDevice: PasswordSyncLocalStore {
        var items: [String: (login: SavedLogin, password: String)] = [:]
        var never: Set<String> = []
        weak var engine: PasswordSyncEngine?

        func savedLogins() async -> [SavedLogin]? { items.values.map(\.login) }
        func passwords(for logins: [SavedLogin]) async -> [String: String] {
            var out: [String: String] = [:]
            for login in logins { out[login.key] = items[login.key]?.password }
            return out
        }
        func apply(saving: [PortableLogin], deleting: [SavedLogin]) async -> Set<String> {
            for login in saving { items[login.key] = (SavedLogin(origin: login.origin, username: login.username, modified: Date()), login.password) }
            for login in deleting { items[login.key] = nil }
            return Set(saving.map(\.key) + deleting.map(\.key))
        }
        var neverSaveOrigins: [String] { Array(never) }
        func setNeverSave(_ origin: String, _ value: Bool) { if value { never.insert(origin) } else { never.remove(origin) } }

        func save(_ origin: String, _ user: String, _ password: String) {
            let login = SavedLogin(origin: origin, username: user, modified: Date())
            items[login.key] = (login, password)
            engine?.localSaved([(login, password)])
        }
        func delete(_ origin: String, _ user: String) {
            guard let item = items.removeValue(forKey: PasswordSyncKey.login(origin: origin, username: user)) else { return }
            engine?.localDeleted([item.login])
        }
        func password(_ origin: String, _ user: String) -> String? { items[PasswordSyncKey.login(origin: origin, username: user)]?.password }
    }

    @MainActor private final class Runner {
        var passed = 0, failed = 0

        func check(_ ok: Bool, _ name: String) {
            if ok { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name)") }
            fflush(stdout)
        }

        func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

        func until(_ timeout: Double = 8, _ condition: () async -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if await condition() { return true }
                await sleep(0.1)
            }
            return await condition()
        }

        func login(_ origin: String, _ user: String) -> Login { Login(origin: SiteOrigin(string: origin)!, username: user) }

        /// What Kite's store holds for a login (read like a fill would, memory store: no prompt).
        func kite(_ origin: String, _ user: String) async -> String? {
            await withCheckedContinuation { continuation in
                PasswordStore.shared.whenLoaded {
                    guard PasswordStore.shared.logins.contains(self.login(origin, user)) else { continuation.resume(returning: nil); return }
                    PasswordStore.shared.password(for: self.login(origin, user)) { continuation.resume(returning: $0) }
                }
            }
        }

        func save(_ origin: String, _ user: String, _ password: String) async {
            await withCheckedContinuation { continuation in
                PasswordStore.shared.save([(login(origin, user), password)]) { _ in continuation.resume() }
            }
        }

        func command(_ name: String, _ args: [String: Any] = [:]) async -> Any? {
            await withCheckedContinuation { continuation in
                LoginSync.shared.handle(name, args) { value, _ in continuation.resume(returning: value) }
            }
        }

        func run() async {
            let sync = PasswordSync.shared
            let cloud = URL(fileURLWithPath: (LoginSync.testFolder! as NSString).expandingTildeInPath, isDirectory: true)
                .appendingPathComponent("passwords", isDirectory: true)
            LoginSync.shared.enabled = true
            sync.didFinishLaunching()

            // Device B, the iPhone's role.
            let other = OtherDevice()
            let transport = FolderTransport(folder: cloud, secret: PasswordSync.zoneName)
            transport.pollInterval = 0.2
            var options = PasswordSyncEngine.Options()
            options.sendDelay = 0.2
            let phone = PasswordSyncEngine(transport: transport, local: other,
                                           stateURL: AppPaths.support.appendingPathComponent("phone-passwords.state"), options: options)
            other.engine = phone
            await phone.start()

            // 1. Saved before password sync is on: not sent.
            await save("https://alpha.test", "ann", "alpha-1")
            await sleep(0.6)
            check(other.items.isEmpty && !sync.isOn, "off by default: a saved login stays on this Mac")

            // 2. Turning it on asks for Touch ID; refused, it stays off.
            PasswordSync.testDeniesTouchID = true
            let denied = await command("loginSync.passwords", ["enabled": true]) as? [String: Any]
            PasswordSync.testDeniesTouchID = false
            check(denied?["error"] != nil && !sync.isOn && sync.authorizations == 1, "Touch ID refused: password sync stays off")

            // 3. Allowed once: the stored login goes out.
            let on = await command("loginSync.passwords", ["enabled": true]) as? [String: Any]
            check(on?["enabled"] as? Bool == true && sync.isOn, "Touch ID given: password sync is on")
            check(await until { other.password("https://alpha.test", "ann") == "alpha-1" }, "the login stored before reaches the other device")
            check(sync.authorizations == 2, "one Touch ID for that first sync")

            // 4. Saved, changed and deleted while Kite runs: sent from memory, no Touch ID.
            await save("https://beta.test", "ben", "beta-1")
            check(await until { other.password("https://beta.test", "ben") == "beta-1" }, "a new login goes out")
            await save("https://alpha.test", "ann", "alpha-2")
            check(await until { other.password("https://alpha.test", "ann") == "alpha-2" }, "a changed password goes out")
            check(sync.authorizations == 2, "no Touch ID for those")

            // 5. The other device's changes are written here without Touch ID.
            other.save("https://gamma.test:8443", "gus", "gamma-1")
            check(await until { await self.kite("https://gamma.test:8443", "gus") == "gamma-1" }, "a login from the other device is saved here")
            other.save("https://beta.test", "ben", "beta-2")
            check(await until { await self.kite("https://beta.test", "ben") == "beta-2" }, "a password changed there replaces this Mac's")
            check(sync.authorizations == 2, "no Touch ID for incoming logins")

            // 6. Deletions, both ways.
            await withCheckedContinuation { continuation in
                PasswordStore.shared.delete(login("https://beta.test", "ben")) { _ in continuation.resume() }
            }
            check(await until { other.password("https://beta.test", "ben") == nil }, "a login deleted here goes away there")
            other.delete("https://gamma.test:8443", "gus")
            check(await until { await self.kite("https://gamma.test:8443", "gus") == nil }, "a login deleted there goes away here")

            // 7. "Never save" sites.
            PasswordStore.shared.setNeverSave("https://never.test", true)
            check(await until { other.never.contains("https://never.test") }, "a \"never save\" site reaches the other device")
            other.never.remove("https://never.test")
            phone.localNeverSave("https://never.test", false)
            check(await until { !PasswordStore.shared.isNeverSaved(SiteOrigin(string: "https://never.test")!) }, "and its removal comes back")

            // 8. A login the hooks didn't see (like older items copied in) waits for Touch ID.
            await withCheckedContinuation { continuation in
                PasswordStore.shared.applySynced(saving: [(login("https://delta.test", "dee"), "delta-1")], deleting: []) { _ in continuation.resume() }
            }
            NotificationCenter.default.post(name: .passwordsDidChange, object: nil)
            check(await until { (sync.settingsJSON()["waiting"] as? Int) == 1 }, "an unread login waits (Settings shows 1)")
            await sleep(0.6)
            check(other.password("https://delta.test", "dee") == nil, "and isn't sent half-known")
            let sent = await command("loginSync.passwords.send") as? [String: Any]
            check(sent?["waiting"] as? Int == 0 && sync.authorizations == 3, "Send asks for Touch ID once")
            check(await until { other.password("https://delta.test", "dee") == "delta-1" }, "then it reaches the other device")

            // 9. Nothing in the clear on disk.
            sync.flushAndPersist()
            let files = ((try? FileManager.default.contentsOfDirectory(at: AppPaths.support.appendingPathComponent("LoginSync"), includingPropertiesForKeys: nil)) ?? [])
                + ((try? FileManager.default.contentsOfDirectory(at: cloud, includingPropertiesForKeys: nil)) ?? [])
            let leaked = files.contains { file in
                let text = String(decoding: (try? Data(contentsOf: file)) ?? Data(), as: UTF8.self)
                return ["ann", "alpha", "beta-", "delta", "never.test"].contains(where: text.contains)
            }
            check(!files.isEmpty && !leaked, "state and synced files hold no sites, usernames or passwords (\(files.count) files)")
            // Its digests can't be checked against guesses without their key, which isn't in the file.
            let stateFile = AppPaths.support.appendingPathComponent("LoginSync").appendingPathComponent(PasswordSync.zoneName + ".state")
            let state = (try? Data(contentsOf: stateFile)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
            let excluded = (try? stateFile.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup ?? false
            check(state?["entries"] != nil && state?["salt"] == nil && excluded, "the password state file has no key for its digests and stays out of backups")

            // 10. Remove synced data from iCloud: the passwords' zone goes too, no password is lost.
            let removed = await command("loginSync.removeRemote")
            check(removed as? Bool == true, "Remove synced data succeeds")
            let records = ((try? FileManager.default.contentsOfDirectory(atPath: cloud.path)) ?? []).filter { $0.hasSuffix(".rec") }
            check(records.isEmpty && !sync.isOn, "the passwords' zone is empty and password sync is off")
            check(await until { phone.status == .removedRemotely }, "the other device stops")
            check(await self.kite("https://alpha.test", "ann") == "alpha-2" && other.password("https://alpha.test", "ann") == "alpha-2",
                  "both devices keep their passwords")
            phone.stop()
        }
    }
}
#endif
