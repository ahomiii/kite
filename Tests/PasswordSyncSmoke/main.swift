import CryptoKit
import Foundation
import LoginSyncKit

// Password sync with two and three simulated devices: in-memory password stores syncing through
// the folder transport (sealed files, CloudKit-like conflicts). Add, change, delete, concurrent
// changes, a first sync that merges, "never save" sites, tombstones that don't resurrect, a
// device whose reads need Touch ID, no end-to-end encryption, relaunches, zone removal, no loops;
// and the review's cases: a change that couldn't be written retried after a relaunch, duplicate
// records, a first fetch that fails, hooks while sync is off, an unrecorded newer change here, the
// state file without its key, too long passwords, pruned tombstones.
// `swift run PasswordSyncSmoke` prints "PASSWORD SYNC SMOKE: n passed, m failed". Test values only.

@MainActor
final class MemoryPasswords: PasswordSyncLocalStore {
    var items: [String: (login: SavedLogin, password: String)] = [:]
    var never: Set<String> = []
    /// Like the Mac's Touch ID items: nothing is read unless `authorized`.
    var needsAuth = false
    var authorized = false
    var reads = 0
    /// Like a locked iPhone: writes of other devices' changes fail.
    var failWrites = false
    var listUnavailable = false
    weak var engine: PasswordSyncEngine?

    func savedLogins() async -> [SavedLogin]? { listUnavailable ? nil : items.values.map(\.login) }
    func passwords(for logins: [SavedLogin]) async -> [String: String] {
        guard !needsAuth || authorized else { return [:] }
        var out: [String: String] = [:]
        for login in logins { if let item = items[login.key] { out[login.key] = item.password; reads += 1 } }
        return out
    }
    func apply(saving: [PortableLogin], deleting: [SavedLogin]) async -> Set<String> {
        guard !failWrites else { return [] }
        var done: Set<String> = []
        for login in saving {
            let created = items[login.key]?.login.created ?? Date()
            items[login.key] = (SavedLogin(origin: login.origin, username: login.username, created: created, modified: Date()), login.password)
            // What the real stores do: their change hooks fire for these writes too.
            engine?.localSaved([(items[login.key]!.login, login.password)])
            done.insert(login.key)
        }
        for login in deleting {
            items[login.key] = nil
            engine?.localDeleted([login])
            done.insert(login.key)
        }
        return done
    }
    var neverSaveOrigins: [String] { Array(never) }
    func setNeverSave(_ origin: String, _ value: Bool) {
        if value { never.insert(origin) } else { never.remove(origin) }
        engine?.localNeverSave(origin, value)
    }

    // What the user does.
    func save(_ origin: String, _ user: String, _ password: String, at date: Date = Date()) {
        let key = PasswordSyncKey.login(origin: origin, username: user)
        let login = SavedLogin(origin: origin, username: user, created: items[key]?.login.created ?? date, modified: date)
        items[key] = (login, password)
        engine?.localSaved([(login, password)])
    }
    /// Saved while sync wasn't told (an older copy, another kind of import): found by a scan.
    func saveQuietly(_ origin: String, _ user: String, _ password: String, at date: Date = Date()) {
        let key = PasswordSyncKey.login(origin: origin, username: user)
        items[key] = (SavedLogin(origin: origin, username: user, created: date, modified: date), password)
    }
    func delete(_ origin: String, _ user: String) {
        let key = PasswordSyncKey.login(origin: origin, username: user)
        guard let item = items.removeValue(forKey: key) else { return }
        engine?.localDeleted([item.login])
    }
    func password(_ origin: String, _ user: String) -> String? { items[PasswordSyncKey.login(origin: origin, username: user)]?.password }
}

@MainActor
final class Device {
    let name: String
    let store: MemoryPasswords
    var engine: PasswordSyncEngine
    var transport: FolderTransport
    let stateURL: URL
    let cloud: URL
    /// The keychain's role: where the digests' key is kept (nil: in the state file, as before).
    let salts: MemorySaltStore?
    var setup: (FolderTransport, inout PasswordSyncEngine.Options) -> Void

    init(name: String, cloud: URL, stateURL: URL, store: MemoryPasswords, salts: MemorySaltStore? = nil,
         setup: @escaping (FolderTransport, inout PasswordSyncEngine.Options) -> Void = { _, _ in }) {
        self.name = name
        self.cloud = cloud
        self.stateURL = stateURL
        self.store = store
        self.salts = salts
        self.setup = setup
        (engine, transport) = Self.make(store: store, cloud: cloud, stateURL: stateURL, salts: salts, setup: setup)
    }

    /// The transport keeps what it fetched across launches (CloudKit's change token), next to the state.
    static func make(store: MemoryPasswords, cloud: URL, stateURL: URL, salts: MemorySaltStore? = nil,
                     setup: (FolderTransport, inout PasswordSyncEngine.Options) -> Void = { _, _ in }) -> (PasswordSyncEngine, FolderTransport) {
        let transport = FolderTransport(folder: cloud, secret: "smoke-passwords", stateURL: stateURL.appendingPathExtension("transport"))
        transport.pollInterval = 0.15
        var options = PasswordSyncEngine.Options()
        options.sendDelay = 0.15
        setup(transport, &options)
        let engine = PasswordSyncEngine(transport: transport, local: store, stateURL: stateURL, saltStore: salts, options: options)
        store.engine = engine
        return (engine, transport)
    }

    /// Quits and launches again: a new engine and transport from the state files.
    func relaunch() async {
        engine.stop()
        SyncStatePreload.start(logins: nil, passwords: stateURL.deletingPathExtension())   // as Kite's launch does
        defer { SyncStatePreload.end() }
        (engine, transport) = Self.make(store: store, cloud: cloud, stateURL: stateURL, salts: salts, setup: setup)
        await engine.start()
    }

    /// Killed (iOS ends a suspended app): nothing more is saved, the next launch reads the files.
    func kill() {
        engine.persistNow()
        transport.stop()
    }
}

@MainActor
final class Smoke {
    var passed = 0, failed = 0
    let dir: URL

    init() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("password-sync-smoke-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func check(_ ok: Bool, _ name: String) {
        if ok { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name)") }
        fflush(stdout)
    }

    func until(_ timeout: Double = 5, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    func device(_ name: String, zone: String = "cloud", salts: MemorySaltStore? = nil,
                setup: @escaping (FolderTransport, inout PasswordSyncEngine.Options) -> Void = { _, _ in }) -> Device {
        Device(name: name, cloud: dir.appendingPathComponent(zone), stateURL: dir.appendingPathComponent("\(zone)-\(name).state"),
               store: MemoryPasswords(), salts: salts, setup: setup)
    }

    func records(_ zone: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent(zone).path)) ?? []).filter { $0.hasSuffix(".rec") }
    }

    /// Two usernames of one site whose logins share a record.
    func sameBucket(_ origin: String) -> (String, String) {
        let first = "first", bucket = PasswordSyncKey.bucket(for: PasswordSyncKey.login(origin: origin, username: first))
        for i in 0... where PasswordSyncKey.bucket(for: PasswordSyncKey.login(origin: origin, username: "user\(i)")) == bucket {
            return (first, "user\(i)")
        }
        fatalError()
    }

    func run() async {
        await basics()
        await firstSyncMerge()
        await touchIDDevice()
        await noEncryption()
        await removal()
        await unavailableInventory()
        await unappliedAfterRelaunch()
        await duplicateRecords()
        await failedFirstFetch()
        await hooksWhileOff()
        await unrecordedNewerChange()
        await keyOutsideTheStateFile()
        await tooLong()
        await prunedTombstones()
        try? FileManager.default.removeItem(at: dir)
    }

    // Three devices: add, change, delete, concurrent changes, "never save", tombstones, loops.
    func basics() async {
        print("three devices")
        let a = device("A"), b = device("B"), c = device("C")
        await a.engine.start(); await b.engine.start(); await c.engine.start()
        let site = "https://example.com", other = "https://shop.example.org:8443"

        // 1. Add on A reaches B and C.
        a.store.save(site, "anna@example.com", "pass-1")
        check(await until { b.store.password(site, "anna@example.com") == "pass-1" && c.store.password(site, "anna@example.com") == "pass-1" },
              "a login saved on A reaches B and C")
        // A port and a username differing only in case are other logins.
        a.store.save(other, "Anna", "pass-port")
        a.store.save(other, "anna", "pass-lower")
        check(await until { b.store.password(other, "Anna") == "pass-port" && b.store.password(other, "anna") == "pass-lower" },
              "origin with a port, usernames that differ in case: separate logins")

        // 2. Change on B reaches A and C.
        b.store.save(site, "anna@example.com", "pass-2")
        check(await until { a.store.password(site, "anna@example.com") == "pass-2" && c.store.password(site, "anna@example.com") == "pass-2" },
              "a password changed on B reaches A and C")

        // 3. Delete on C reaches A and B.
        c.store.delete(other, "Anna")
        check(await until { a.store.password(other, "Anna") == nil && b.store.password(other, "Anna") == nil },
              "a login deleted on C goes away on A and B")
        check(a.store.password(other, "anna") == "pass-lower", "the other login of that site stays")

        // 4. No loops: once quiet, nothing more is sent.
        await sleep(1.2)
        let saves = a.transport.saves + b.transport.saves + c.transport.saves
        await sleep(1.5)
        check(a.transport.saves + b.transport.saves + c.transport.saves == saves, "no sync loop (\(saves) saves, then none)")
        check(b.engine.debugEntry(PasswordSyncKey.login(origin: site, username: "anna@example.com"))?.pending == false, "nothing left pending")
        check([a, b, c].allSatisfy { $0.engine.debugHeldBuckets.isEmpty },
              "once quiet, no device holds other devices' passwords in memory (\([a, b, c].map { $0.engine.debugHeldBuckets.count }))")

        // 5. Concurrent changes: B offline changes later than A; B's wins everywhere.
        b.engine.stop()
        a.store.save(site, "anna@example.com", "pass-A-earlier")
        check(await until { c.store.password(site, "anna@example.com") == "pass-A-earlier" }, "A's change reaches C while B is offline")
        await sleep(0.2)
        b.store.save(site, "anna@example.com", "pass-B-later")
        await b.relaunch()
        check(await until { a.store.password(site, "anna@example.com") == "pass-B-later" && c.store.password(site, "anna@example.com") == "pass-B-later"
                            && b.store.password(site, "anna@example.com") == "pass-B-later" },
              "concurrent change: the later one (B, made offline) wins on every device")
        // The reverse: an offline change older than the server's loses.
        c.engine.stop()
        c.store.save(site, "anna@example.com", "pass-C-older", at: Date().addingTimeInterval(-60))
        a.store.save(site, "anna@example.com", "pass-A-newest")
        await sleep(0.6)
        await c.relaunch()
        check(await until { c.store.password(site, "anna@example.com") == "pass-A-newest" && b.store.password(site, "anna@example.com") == "pass-A-newest" },
              "concurrent change: an older offline change loses to the newer one")

        // 6. "Never save" sites sync, both ways.
        a.store.setNeverSave("https://bank.example", true)
        check(await until { b.store.never.contains("https://bank.example") && c.store.never.contains("https://bank.example") },
              "a \"never save\" site reaches the other devices")
        c.store.setNeverSave("https://bank.example", false)
        check(await until { !a.store.never.contains("https://bank.example") && !b.store.never.contains("https://bank.example") },
              "removing it from the list reaches them too")

        // 7. Tombstones don't resurrect: B offline keeps an old copy; A deletes; B comes back.
        a.store.save("https://old.example", "ben", "old-pass")
        check(await until { b.store.password("https://old.example", "ben") == "old-pass" }, "B has the login before going offline")
        b.engine.stop()
        a.store.delete("https://old.example", "ben")
        await sleep(0.6)
        await b.relaunch()
        check(await until { b.store.password("https://old.example", "ben") == nil }, "B, back online, deletes its old copy")
        await sleep(1)
        check(a.store.password("https://old.example", "ben") == nil && c.store.password("https://old.example", "ben") == nil,
              "the deleted login doesn't come back from B")
        // A late joiner with an older copy of that deleted login.
        let d = device("D")
        d.store.saveQuietly("https://old.example", "ben", "old-pass", at: Date().addingTimeInterval(-3600))
        d.store.saveQuietly("https://new.example", "dora", "dora-pass", at: Date().addingTimeInterval(-3600))
        await d.engine.start()
        check(await until { a.store.password("https://new.example", "dora") == "dora-pass" }, "a late joiner's own logins reach the others")
        check(d.store.password("https://old.example", "ben") == nil && a.store.password("https://old.example", "ben") == nil,
              "a late joiner's copy older than the deletion is deleted, not resurrected")

        // 8. A deletion made just before quitting (not sent yet) goes out after the relaunch.
        a.transport.encryptionAvailable = false   // holds the send back
        a.store.delete(site, "anna@example.com")
        await sleep(0.5)
        check(b.store.password(site, "anna@example.com") != nil, "a deletion that couldn't be sent stays here")
        a.engine.stop()
        let (engine, transport) = Device.make(store: a.store, cloud: a.cloud, stateURL: a.stateURL)
        a.engine = engine; a.transport = transport
        await a.engine.start()
        check(await until { b.store.password(site, "anna@example.com") == nil && c.store.password(site, "anna@example.com") == nil },
              "after a relaunch, the pending deletion reaches the others (the key came from the server's copy)")

        // 9. State on disk: digests and times only.
        a.engine.persistNow(); b.engine.persistNow()
        let state = (try? Data(contentsOf: a.stateURL)) ?? Data()
        let text = String(decoding: state, as: UTF8.self)
        check(!state.isEmpty && !["anna", "example.com", "pass-", "bank.example", "dora"].contains(where: text.contains),
              "the state file holds no sites, usernames or passwords")
        // Echo-free: B wrote A's values without sending them back.
        check(b.engine.appliedCount > 0, "B wrote \(b.engine.appliedCount) changes from the others")

        for device in [a, b, c, d] { device.engine.stop() }
    }

    // A Mac with 100 logins and a phone with 5 (one in common, changed later on the phone).
    func firstSyncMerge() async {
        print("first sync")
        let mac = device("Mac", zone: "merge"), phone = device("Phone", zone: "merge")
        let old = Date().addingTimeInterval(-86_400 * 30)
        for i in 0..<100 { mac.store.saveQuietly("https://site\(i).example", "user\(i)", "mac-\(i)", at: old) }
        for i in 0..<4 { phone.store.saveQuietly("https://phone\(i).example", "p\(i)", "phone-\(i)", at: old) }
        phone.store.saveQuietly("https://site7.example", "user7", "phone-newer", at: old.addingTimeInterval(3600))
        phone.store.never = ["https://never.example"]
        await phone.engine.start()
        await mac.engine.start()
        check(await until(8) { mac.store.items.count == 104 && phone.store.items.count == 104 },
              "both end with 104 logins (mac \(mac.store.items.count), phone \(phone.store.items.count)): merged, nothing deleted")
        check(mac.store.password("https://site7.example", "user7") == "phone-newer" && phone.store.password("https://site7.example", "user7") == "phone-newer",
              "the login both had: the later change wins")
        check(mac.store.password("https://site42.example", "user42") == "mac-42", "the Mac's own logins keep their passwords")
        check(await until { mac.store.never.contains("https://never.example") }, "the phone's \"never save\" list reaches the Mac")
        check(mac.transport.saves <= 260, "the merge took \(mac.transport.saves) record saves on the Mac (at most one per bucket and round)")
        mac.engine.stop(); phone.engine.stop()
    }

    // A device whose passwords can't be read without Touch ID (the Mac's protected keychain).
    func touchIDDevice() async {
        print("Touch ID device")
        let mac = device("Mac", zone: "touchid"), phone = device("Phone", zone: "touchid")
        mac.store.needsAuth = true
        for i in 0..<3 { mac.store.saveQuietly("https://stored\(i).example", "u\(i)", "stored-\(i)") }
        await phone.engine.start()
        await mac.engine.start()
        check(mac.engine.waitingCount == 3 && mac.store.reads == 0, "without Touch ID nothing is read: 3 logins wait")
        await sleep(0.6)
        check(phone.store.items.isEmpty, "and nothing half-known is sent")
        // Saved while Kite runs: sent from memory, no read.
        mac.store.save("https://live.example", "liv", "live-pass")
        check(await until { phone.store.password("https://live.example", "liv") == "live-pass" } && mac.store.reads == 0,
              "a login saved while syncing goes out without reading the keychain")
        // Incoming writes need no Touch ID either.
        phone.store.save("https://phone.example", "pho", "phone-pass")
        check(await until { mac.store.password("https://phone.example", "pho") == "phone-pass" }, "another device's login is written without Touch ID")
        // The user allows it once: the stored logins go out.
        mac.store.authorized = true
        await mac.engine.scan()
        mac.store.authorized = false
        check(mac.engine.waitingCount == 0, "after Touch ID nothing waits")
        check(await until { (0..<3).allSatisfy { phone.store.password("https://stored\($0).example", "u\($0)") == "stored-\($0)" } },
              "the stored logins reach the phone")
        mac.engine.stop(); phone.engine.stop()
    }

    func noEncryption() async {
        print("no end-to-end encryption")
        let a = device("A", zone: "e2e"), b = device("B", zone: "e2e")
        a.transport.encryptionAvailable = false
        await a.engine.start(); await b.engine.start()
        a.store.save("https://secret.example", "sam", "sam-pass")
        check(await until { a.engine.status == .encryptionUnavailable }, "the status says end-to-end encryption is unavailable")
        await sleep(0.6)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("e2e").path)) ?? []
        check(!files.contains { $0.hasSuffix(".rec") } && b.store.items.isEmpty, "nothing was sent")
        a.transport.encryptionAvailable = true
        await a.engine.flush()
        check(await until { b.store.password("https://secret.example", "sam") == "sam-pass" }, "once it is available, the change goes out")
        a.engine.stop(); b.engine.stop()
    }

    func removal() async {
        print("removal")
        let a = device("A", zone: "remove"), b = device("B", zone: "remove")
        await a.engine.start(); await b.engine.start()
        a.store.save("https://keep.example", "kim", "kim-pass")
        check(await until { b.store.password("https://keep.example", "kim") == "kim-pass" }, "synced before removal")
        do { try await a.engine.removeRemoteData() } catch { check(false, "removal threw \(error)") }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("remove").path)) ?? []
        check(!files.contains { $0.hasSuffix(".rec") }, "the zone's records are gone")
        check(await until { b.engine.status == .removedRemotely && !b.engine.isRunning }, "the other device stops: removed from iCloud")
        check(a.store.password("https://keep.example", "kim") == "kim-pass" && b.store.password("https://keep.example", "kim") == "kim-pass",
              "no device loses its passwords")
        // Turned on again: a first sync, which merges.
        b.store.save("https://after.example", "al", "al-pass")
        await a.engine.start(); await b.engine.start()
        check(await until { a.store.password("https://after.example", "al") == "al-pass" && b.store.items.count == 2 },
              "turned on again, both sides merge")
        a.engine.stop(); b.engine.stop()
    }

    // Review finding 1: a change that couldn't be written here (a locked iPhone) arrives after a
    // relaunch, although the transport doesn't fetch it again by itself.
    func unavailableInventory() async {
        let a = device("A", zone: "inventory"), b = device("B", zone: "inventory")
        let origin = "https://inventory.example"
        b.store.saveQuietly(origin, "one", "new", at: Date().addingTimeInterval(30))
        b.store.listUnavailable = true
        await a.engine.start()
        await b.engine.start()
        a.store.save(origin, "one", "old")
        a.store.save(origin, "two", "other")
        check(await until { !b.engine.debugUnapplied.isEmpty }, "unavailable keychain defers remote changes")
        check(b.store.password(origin, "one") == "new" && b.store.password(origin, "two") == nil, "failed inventory never behaves like an empty store")
        b.store.listUnavailable = false
        await b.engine.fetch()
        check(await until { b.store.password(origin, "two") == "other" }, "deferred login is retried on unlock")
        check(b.store.password(origin, "one") == "new", "newer local password survives the retry")
        a.engine.stop(); b.engine.stop()
    }

    func unappliedAfterRelaunch() async {
        print("a change not written here, then a relaunch")
        let a = device("A", zone: "unapplied"), b = device("B", zone: "unapplied")
        await a.engine.start(); await b.engine.start()
        b.store.failWrites = true
        a.store.save("https://locked.example", "lou", "locked-pass")
        await sleep(1)
        check(b.store.password("https://locked.example", "lou") == nil, "the write failed on B (locked)")
        b.kill()   // iOS ends the app; the transport's fetch state is saved
        b.store.failWrites = false
        await b.relaunch()
        check(await until { b.store.password("https://locked.example", "lou") == "locked-pass" }, "after the relaunch the change is written")
        await sleep(0.5)
        check(b.engine.debugUnapplied.isEmpty, "nothing is left to retry")
        a.engine.stop(); b.engine.stop()
    }

    // Review finding 2: two devices make a record for the same bucket at the same time. The kept
    // record must end up with both logins before the other one is deleted.
    func duplicateRecords() async {
        print("duplicate records")
        let quiet: (FolderTransport, inout PasswordSyncEngine.Options) -> Void = { transport, _ in
            transport.uniqueRecordNames = true
            transport.pollInterval = 1000   // no fetch until asked
        }
        let a = device("A", zone: "dup", setup: quiet), b = device("B", zone: "dup", setup: quiet)
        await a.engine.start(); await b.engine.start()
        let origin = "https://dup.example", (u1, u2) = sameBucket(origin)
        a.store.save(origin, u1, "pass-a")
        b.store.save(origin, u2, "pass-b")
        check(await until { self.records("dup").count == 2 }, "each device made its own record for the bucket")
        for _ in 0..<3 {
            await a.engine.fetch(); await b.engine.fetch()
            await sleep(0.5)
        }
        check(await until { self.records("dup").count == 1 }, "one record is left")
        let c = device("C", zone: "dup")
        await c.engine.start()
        check(await until { c.store.password(origin, u1) == "pass-a" && c.store.password(origin, u2) == "pass-b" },
              "a new device gets both logins: nothing was lost with the dropped record")
        check(a.store.password(origin, u2) == "pass-b" && b.store.password(origin, u1) == "pass-a", "both devices have both")
        for device in [a, b, c] { device.engine.stop() }
    }

    // Review finding 2, second part: when the first fetch fails nothing is sent (a record this
    // device doesn't know yet would be made twice); once a fetch gets through, it joins.
    func failedFirstFetch() async {
        print("first fetch fails")
        let a = device("A", zone: "offline")
        await a.engine.start()
        a.store.save("https://first.example", "fay", "fay-pass")
        check(await until { self.records("offline").count == 1 }, "A's record is on the server")
        let b = device("B", zone: "offline") { transport, _ in transport.fetchFails = true; transport.uniqueRecordNames = true }
        b.store.saveQuietly("https://first.example", "fay", "fay-older", at: Date().addingTimeInterval(-3600))
        b.store.saveQuietly("https://second.example", "sid", "sid-pass")
        await b.engine.start()
        await sleep(0.8)
        check(!b.engine.hasJoined && records("offline").count == 1, "the fetch failed: B hasn't joined and sent nothing")
        b.transport.fetchFails = false
        await b.engine.fetch()
        check(b.engine.hasJoined, "a fetch got through: B joins")
        check(await until { a.store.password("https://second.example", "sid") == "sid-pass" }, "then B's logins go out")
        check(a.store.password("https://first.example", "fay") == "fay-pass" && b.store.password("https://first.example", "fay") == "fay-pass",
              "the server's newer copy wins on B")
        a.engine.stop(); b.engine.stop()
    }

    // Review finding 6: sync turned off on a device, a login deleted there, sync on again in the
    // same session: the deletion must not reach the other devices (turning on is a first sync).
    func hooksWhileOff() async {
        print("changes while sync is off")
        let a = device("A", zone: "off"), b = device("B", zone: "off")
        await a.engine.start(); await b.engine.start()
        a.store.save("https://kept.example", "kay", "kay-pass")
        check(await until { b.store.password("https://kept.example", "kay") == "kay-pass" }, "B has the login")
        a.engine.eraseLocalState()   // the switch turned off
        a.store.delete("https://kept.example", "kay")
        await a.engine.start()       // and on again
        await sleep(1.2)
        check(b.store.password("https://kept.example", "kay") == "kay-pass", "the deletion made while off doesn't reach B")
        check(await until { a.store.password("https://kept.example", "kay") == "kay-pass" }, "the first sync brings it back to A")
        a.engine.stop(); b.engine.stop()
    }

    // Review finding 7: this device changed a login without the engine recording it (another
    // profile's save, a read that needs Touch ID); an older change from another device arrives.
    func unrecordedNewerChange() async {
        print("an unrecorded newer change here")
        let a = device("A", zone: "newer"), b = device("B", zone: "newer")
        await a.engine.start(); await b.engine.start()
        a.store.save("https://mine.example", "max", "pass-1")
        check(await until { b.store.password("https://mine.example", "max") == "pass-1" }, "both have the login")
        b.engine.stop()
        b.store.save("https://mine.example", "max", "pass-b-older")   // offline: recorded, sent at the next launch
        b.engine.persistNow()
        a.store.saveQuietly("https://mine.example", "max", "pass-a-newer", at: Date().addingTimeInterval(10))
        await b.relaunch()
        check(await until { b.engine.debugEntry(PasswordSyncKey.login(origin: "https://mine.example", username: "max"))?.pending == false },
              "B's change went out")
        await sleep(0.6)
        check(a.store.password("https://mine.example", "max") == "pass-a-newer", "the older incoming change doesn't overwrite it")
        await a.engine.scan()
        check(await until { b.store.password("https://mine.example", "max") == "pass-a-newer" }, "a scan sends it; the newer change wins everywhere")
        a.engine.stop(); b.engine.stop()
    }

    /// HMAC-SHA256 truncated to 128 bits, base64: the engine's keyed digest of a password.
    func digest(_ password: String, salt: Data) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(("v\u{1F}" + password).utf8), using: SymmetricKey(data: salt))
        return Data(mac.prefix(16)).base64EncodedString()
    }

    /// Every string and every 16+ byte blob in a property list.
    func strings(_ object: Any) -> (strings: Set<String>, blobs: [Data]) {
        var strings: Set<String> = [], blobs: [Data] = []
        func walk(_ value: Any) {
            switch value {
            case let text as String: strings.insert(text)
            case let data as Data: if data.count >= 16 { blobs.append(data) }
            case let dict as [String: Any]: for (key, item) in dict { strings.insert(key); walk(item) }
            case let array as [Any]: array.forEach(walk)
            default: break
            }
        }
        walk(object)
        return (strings, blobs)
    }

    // Review finding 4: the state file alone can't verify a password guess (its key is elsewhere),
    // and a file from before is moved over without sending anything again.
    func keyOutsideTheStateFile() async {
        print("the state file's key")
        let salts = MemorySaltStore()
        let a = device("A", zone: "salt", salts: salts), b = device("B", zone: "salt")
        await a.engine.start(); await b.engine.start()
        a.store.save("https://guess.example", "gil", "guess-me")
        check(await until { b.store.password("https://guess.example", "gil") == "guess-me" }, "synced")
        a.engine.persistNow()
        let plist = (try? Data(contentsOf: a.stateURL)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } ?? [:]
        let (texts, blobs) = strings(plist)
        let salt = salts.salts.values.first ?? Data()
        check(texts.contains(digest("guess-me", salt: salt)), "control: with the key the guess matches a digest in the file")
        check(!blobs.contains { texts.contains(digest("guess-me", salt: $0)) } && !blobs.contains(salt),
              "without the key, nothing in the file verifies the guess (\(blobs.count) blobs tried)")
        let excluded = (try? a.stateURL.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup ?? false
        check(excluded, "the state file is excluded from backups")

        // B wrote its file before the key moved out: it is moved over, nothing is sent again.
        b.engine.persistNow()
        let before = b.transport.saves + a.transport.saves
        b.engine.stop()
        let moved = Device(name: "B", cloud: b.cloud, stateURL: b.stateURL, store: b.store, salts: MemorySaltStore())
        await moved.engine.start()
        await moved.engine.scan()
        await sleep(1)
        let movedPlist = (try? Data(contentsOf: moved.stateURL)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
        check(movedPlist != nil && movedPlist?["salt"] == nil, "the old file's key is gone from it")
        check(moved.transport.saves + a.transport.saves == before && moved.engine.waitingCount == 0, "moving it over sent nothing")
        moved.store.save("https://guess.example", "gil", "guess-me")   // the same password saved again: no change
        await sleep(0.6)
        check(moved.transport.saves == 0, "the same password is still recognised")
        moved.store.save("https://guess.example", "gil", "changed")
        check(await until { a.store.password("https://guess.example", "gil") == "changed" }, "and a change still goes out")
        a.engine.stop(); moved.engine.stop()
    }

    // Review finding 11b: a huge password stays on its device and doesn't block its record.
    func tooLong() async {
        print("too long")
        let a = device("A", zone: "long"), b = device("B", zone: "long")
        await a.engine.start(); await b.engine.start()
        let origin = "https://long.example", (u1, u2) = sameBucket(origin)
        a.store.save(origin, u1, String(repeating: "x", count: 1_000_000))
        a.store.save(origin, u2, "short-pass")
        check(await until { b.store.password(origin, u2) == "short-pass" }, "a login in the same record still syncs")
        check(b.store.password(origin, u1) == nil, "the 1 MB password stays on its device")
        a.engine.stop(); b.engine.stop()
    }

    // Review finding 11c: tombstones older than their lifetime leave the state file.
    func prunedTombstones() async {
        print("pruned tombstones")
        let a = device("A", zone: "prune") { _, options in options.tombstoneLifetime = 1 }
        await a.engine.start()
        a.store.save("https://gone.example", "gus", "gone-pass")
        await sleep(0.5)
        a.store.delete("https://gone.example", "gus")
        let key = PasswordSyncKey.login(origin: "https://gone.example", username: "gus")
        check(await until { a.engine.debugEntry(key)?.pending == false }, "the deletion was sent")
        await sleep(1.2)
        await a.engine.scan()
        check(a.engine.debugEntry(key) == nil, "an expired tombstone leaves the state file")
        a.engine.stop()
    }
}

Task { @MainActor in
    let smoke = Smoke()
    await smoke.run()
    print("PASSWORD SYNC SMOKE: \(smoke.passed) passed, \(smoke.failed) failed")
    exit(smoke.failed == 0 ? 0 : 1)
}
DispatchQueue.main.asyncAfter(deadline: .now() + 300) { print("PASSWORD SYNC SMOKE: timed out"); exit(2) }
RunLoop.main.run()
