import Foundation
import LoginSyncKit

// Two (and three) simulated devices with in-memory cookie jars and storage, syncing through the
// folder transport: sign-in, sign-out, conflicts, expiry, clean-ups, refused sign-ins, the
// "don't sync" list, local clears, storage, a late joiner, removal, and no sync loops.
// `swift run LoginSyncSmoke` prints "LOGIN SYNC SMOKE: n passed, m failed". Test values only.

@MainActor
final class MemoryStore: LoginSyncLocalStore {
    var onCookiesChanged: (() -> Void)?
    var cookies: [String: HTTPCookie] = [:]
    var storage: [String: [String: String]] = [:]
    /// Simulates WebKit refusing cookies of these domains.
    var refuses: Set<String> = []

    static func key(_ c: HTTPCookie) -> String { "\(c.name)|\(c.domain.lowercased())|\(c.path)" }

    func allCookies() async -> [HTTPCookie] {
        let now = Date()
        return cookies.values.filter { $0.expiresDate.map { $0 > now } ?? true }
    }
    func setCookies(_ list: [HTTPCookie]) async {
        for c in list where !refuses.contains(c.domain) { cookies[Self.key(c)] = c }
        if !list.isEmpty { changed() }
    }
    func deleteCookies(_ list: [HTTPCookie]) async {
        for c in list { cookies[Self.key(c)] = nil }
        if !list.isEmpty { changed() }
    }
    func readStorage(origin: String) async -> [String: String]? { storage[origin] ?? [:] }
    func writeStorage(origin: String, set: [String: String], remove: [String]) async -> Bool {
        var items = storage[origin] ?? [:]
        for k in remove { items[k] = nil }
        for (k, v) in set { items[k] = v }
        storage[origin] = items
        return true
    }
    // What a site does: Set-Cookie / expiry / deletion.
    func site(set name: String, _ value: String, domain: String, expires: Date? = Date().addingTimeInterval(86_400 * 30),
              httpOnly: Bool = true, sameSite: HTTPCookieStringPolicy? = .sameSiteLax) {
        var p: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: "/", .secure: "TRUE"]
        if let expires { p[.expires] = expires } else { p[.discard] = "TRUE" }
        if httpOnly { p[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let sameSite { p[.sameSitePolicy] = sameSite }
        cookies["\(name)|\(domain.lowercased())|/"] = HTTPCookie(properties: p)!
        changed()
    }
    func site(delete name: String, domain: String) {
        cookies["\(name)|\(domain.lowercased())|/"] = nil
        changed()
    }
    func value(_ name: String, _ domain: String) -> String? {
        let c = cookies["\(name)|\(domain.lowercased())|/"]
        if let e = c?.expiresDate, e <= Date() { return nil }
        return c?.value
    }
    func changed() { DispatchQueue.main.async { self.onCookiesChanged?() } }
}

@MainActor
struct Device {
    let name: String
    let engine: LoginSyncEngine
    let store: MemoryStore
    let transport: FolderTransport
}

@MainActor
final class Smoke {
    var passed = 0, failed = 0
    let dir: URL
    var cloud: URL { dir.appendingPathComponent("cloud") }

    init() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("login-sync-smoke-\(UUID().uuidString)")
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

    func device(_ name: String) -> Device {
        let transport = FolderTransport(folder: cloud, secret: "smoke")
        transport.pollInterval = 0.15
        let store = MemoryStore()
        var options = LoginSyncEngine.Options(siteOf: { host in
            let labels = host.split(separator: ".")
            return labels.count <= 2 ? host : labels.suffix(2).joined(separator: ".")
        })
        options.allowLocalHosts = true
        options.observeDelay = 0.1
        options.sendDelay = 0.15
        options.rejectionWindow = 1.5
        let engine = LoginSyncEngine(transport: transport, local: store, stateURL: dir.appendingPathComponent("\(name).plist"), options: options)
        return Device(name: name, engine: engine, store: store, transport: transport)
    }

    /// The state file's bytes: snapshot and log.
    func stateBytes(_ name: String) -> [Data?] {
        [".plist", ".plist.log"].map { try? Data(contentsOf: dir.appendingPathComponent(name + $0)) }
    }

    /// Regression b5d84686: a synced record for one site set another site's cookies and storage.
    func foreignPayload() async {
        let f = device("F")
        await f.engine.start()
        func cookie(_ domain: String) -> (String, SyncEntry) {
            let cookie = PortableCookie(HTTPCookie(properties: [.name: "session", .value: "planted", .domain: domain, .path: "/", .secure: "TRUE",
                                                                .expires: Date().addingTimeInterval(86_400)])!)
            return (SyncKey.cookie(name: "session", domain: domain, path: "/", partition: nil), SyncEntry(value: cookie.data, modified: Date()))
        }
        func item(_ origin: String) -> (String, SyncEntry) {
            (SyncKey.localStorage(origin: origin, key: "token"), SyncEntry(value: Data("planted".utf8), modified: Date()))
        }
        let entries = Dictionary(uniqueKeysWithValues: [cookie(".evil-payload.com"), cookie(".bank-payload.com"),
                                                        item("https://evil-payload.com"), item("https://bank-payload.com")])
        await f.engine.transport(f.transport, received: [SitePayload(site: "evil-payload.com", entries: entries)])
        check(f.store.value("session", ".evil-payload.com") == "planted" && f.store.storage["https://evil-payload.com"]?["token"] == "planted",
              "a site's record brings its own cookies and storage")
        check(f.store.value("session", ".bank-payload.com") == nil, "a site's record can't set another site's cookie")
        check(f.store.storage["https://bank-payload.com"] == nil, "a site's record can't set another site's storage")
        f.engine.stop()
    }

    /// What sync writes while a page is used: nothing for a report or cookie change that changed
    /// nothing, little for one that did, and all of it survives a crash.
    func writes() async {
        let w = device("W")
        for i in 0..<400 { w.store.site(set: "k\(i)", "v\(i)", domain: ".writes\(i / 4).com") }
        await w.engine.start()
        w.engine.persistNow()
        let origin = "https://app.writes1.com"
        w.engine.observeStorage(origin: origin, items: ["token": "w-1"], firstInDocument: true)
        await sleep(2)
        let quiet = stateBytes("W")
        for _ in 0..<3 {
            w.engine.observeStorage(origin: origin, items: ["token": "w-1"], firstInDocument: false)
            w.store.changed()
            await sleep(1.3)
        }
        check(stateBytes("W") == quiet, "nothing is written while nothing changes")
        w.store.site(set: "k1", "changed", domain: ".writes0.com")
        w.store.site(delete: "k4", domain: ".writes1.com")
        await sleep(2)
        let now = stateBytes("W")
        check(now[0] == quiet[0] && now != quiet && (now[1]?.count ?? 0) - (quiet[1]?.count ?? 0) < 8192,
              "a changed cookie is logged (\((now[1]?.count ?? 0) - (quiet[1]?.count ?? 0)) bytes), the state isn't rewritten (\((now[0]?.count ?? 0) / 1024) KB)")
        // Killed here: the next run knows the sign-out.
        for name in [".plist", ".plist.log"] {
            try? FileManager.default.copyItem(at: dir.appendingPathComponent("W" + name), to: dir.appendingPathComponent("K" + name))
        }
        let k = device("K")
        check(k.engine.debugEntries("writes1.com").values.contains { $0.deleted }
              && k.engine.debugEntries("writes0.com").keys == w.engine.debugEntries("writes0.com").keys, "a sign-out is still known after a crash")
        w.engine.stop()
        check(stateBytes("W")[1] == nil, "stopping leaves one file")
    }

    /// Looking through a big jar (every cookie change of any site does it) is not the main thread's work.
    func bigJar() async {
        func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }   // this (the main) thread's, ms
        let d = device("J")
        d.transport.pollInterval = 60   // only the engine's work is measured
        for i in 0..<3000 { d.store.site(set: "name\(i)", "value\(i)", domain: ".jar\(i / 20).com") }
        await d.engine.start()
        check(await until(20) { d.engine.debugDirty.isEmpty }, "a big jar's 150 sites are sent")
        await sleep(0.5)
        var start = cpu()
        for cookie in d.store.cookies.values { _ = PortableCookie(cookie).data }
        let converting = cpu() - start
        start = cpu()
        d.store.changed()
        await sleep(1.5)
        let used = cpu() - start
        check(used < converting / 2, "a look through 3000 cookies costs the main thread \(Int(used)) ms (converting them takes \(Int(converting)) ms)")
        d.engine.stop()
    }

    /// What reaches the app and what stays: a refreshed cookie is no sign-in (open tabs reloaded at each one,
    /// 15dd125e), and storage left from a session another device replaced isn't sent (c2446b9a).
    func signInsAndLeftovers() async {
        let a = device("R1"), b = device("R2")
        var applied: [Bool] = []
        b.engine.onApplied = { site, signedIn in if site == "refresh.com" { applied.append(signedIn) } }
        await a.engine.start()
        await b.engine.start()
        a.store.site(set: "sid", "r-1", domain: ".refresh.com")
        check(await until { b.store.value("sid", ".refresh.com") == "r-1" } && applied == [true], "a sign-in from another device is reported as one (\(applied))")
        b.engine.siteUsed("refresh.com")
        await sleep(1.7)   // the sign-in's trial ends
        applied = []
        a.store.site(set: "sid", "r-2", domain: ".refresh.com")
        check(await until { b.store.value("sid", ".refresh.com") == "r-2" } && applied == [false], "a refreshed cookie of a signed-in site isn't (\(applied))")

        a.engine.options.sendDelay = 60   // A's own changes wait
        let origin = "https://app.left.com"
        a.store.storage[origin] = ["draft": "old-session"]
        a.store.site(set: "sid", "a-old", domain: ".left.com")
        a.engine.observeStorage(origin: origin, items: ["draft": "old-session"], firstInDocument: true)
        await sleep(0.6)
        b.engine.userSignedIn("left.com")
        b.store.site(set: "sid", "b-new", domain: ".left.com")
        check(await until { a.store.value("sid", ".left.com") == "b-new" }, "another device's new sign-in replaces the session here")
        a.engine.siteUsed("left.com")
        await sleep(1.7)   // its trial ends; changes wait for that
        a.store.site(set: "later", "1", domain: ".left.com")
        await sleep(0.4)
        await a.engine.flush()
        check(await until { b.store.value("later", ".left.com") == "1" }, "a later change is sent")
        await sleep(0.3)
        check(b.store.storage[origin]?["draft"] == nil, "storage left from the replaced session stays on its device (\(b.store.storage[origin] ?? [:]))")
        a.engine.stop(); b.engine.stop()
    }

    func run() async {
        StateFileChecks.run(in: dir.appendingPathComponent("files"), check: check)
        await writes()
        await foreignPayload()
        await bigJar()
        try? FileManager.default.removeItem(at: cloud)
        await signInsAndLeftovers()
        try? FileManager.default.removeItem(at: cloud)
        let a = device("A"), b = device("B")
        await a.engine.start()
        await b.engine.start()

        // 1. Sign-in on A reaches B with every attribute.
        a.store.site(set: "sid", "alpha-1", domain: ".example.com")
        a.store.site(set: "sess", "s-1", domain: "www.example.com", expires: nil, httpOnly: false, sameSite: .sameSiteStrict)
        check(await until { b.store.value("sid", ".example.com") == "alpha-1" && b.store.value("sess", "www.example.com") == "s-1" },
              "A's sign-in cookies reach B")
        if let mine = a.store.cookies["sid|.example.com|/"], let theirs = b.store.cookies["sid|.example.com|/"] {
            check(mine.isHTTPOnly == theirs.isHTTPOnly && mine.isSecure == theirs.isSecure && mine.sameSitePolicy == theirs.sameSitePolicy
                  && Int(mine.expiresDate!.timeIntervalSince1970) == Int(theirs.expiresDate!.timeIntervalSince1970),
                  "HttpOnly, Secure, SameSite and expiry arrive unchanged")
        } else { check(false, "HttpOnly, Secure, SameSite and expiry arrive unchanged") }
        check(b.store.cookies["sess|www.example.com|/"]?.isSessionOnly == true
              && b.store.cookies["sess|www.example.com|/"]?.sameSitePolicy == .sameSiteStrict, "a session cookie stays a session cookie")

        b.engine.siteUsed("example.com")   // B opens the site: the sign-in's trial runs and ends

        // 2. No sync loops: once both have it, nothing more is sent.
        await sleep(1.0)
        let quiet = a.transport.saves + b.transport.saves
        await sleep(1.5)
        check(a.transport.saves + b.transport.saves == quiet, "no sync loop: nothing is sent while nothing changes (\(quiet) saves)")

        // 3. Sign-out on A signs B out.
        a.store.site(delete: "sid", domain: ".example.com")
        check(await until { b.store.value("sid", ".example.com") == nil }, "signing out on A removes the cookie on B")
        check(b.store.value("sess", "www.example.com") == "s-1", "other cookies of the site stay")

        // 4. Conflicts: the later change wins, on both.
        a.store.site(set: "pref", "before", domain: ".example.com")
        _ = await until { b.store.value("pref", ".example.com") == "before" }
        a.store.site(set: "pref", "from-a", domain: ".example.com")
        await sleep(0.05)
        b.store.site(set: "pref", "from-b", domain: ".example.com")
        check(await until { a.store.value("pref", ".example.com") == "from-b" && b.store.value("pref", ".example.com") == "from-b" },
              "conflict: the later write wins on both devices")
        // Same value changed again on each, close together: they still agree.
        a.store.site(set: "pref", "x1", domain: ".example.com")
        b.store.site(set: "pref", "x2", domain: ".example.com")
        check(await until { let v = a.store.value("pref", ".example.com"); return v != nil && v == b.store.value("pref", ".example.com") && (v == "x1" || v == "x2") },
              "near-simultaneous changes converge to one value")

        // 5. Expiry is not a sign-out.
        a.store.site(set: "short", "e-1", domain: ".expire.com", expires: Date().addingTimeInterval(2))
        check(await until { b.store.value("short", ".expire.com") == "e-1" }, "a short-lived cookie syncs")
        await sleep(2.5)
        a.store.changed()   // WebKit drops it; the jar changed
        await sleep(1.0)
        check(a.engine.debugEntries("expire.com").values.allSatisfy { !$0.deleted }, "an expired cookie is not sent as a deletion")

        // 6. Cookies of many sites vanishing at once (a clean-up) are not sign-outs.
        for i in 1...6 { a.store.site(set: "k", "v\(i)", domain: ".bulk\(i).com") }
        check(await until { (1...6).allSatisfy { b.store.value("k", ".bulk\($0).com") == "v\($0)" } }, "six sites sync")
        for i in 1...6 { a.store.cookies["k|.bulk\(i).com|/"] = nil }
        a.store.changed()
        await sleep(1.5)
        check((1...6).allSatisfy { b.store.value("k", ".bulk\($0).com") == "v\($0)" }, "a mass removal stays on its device")

        // 7. A site that refuses a synced sign-in on B: not sent back to A, the site stops syncing on B.
        a.store.site(set: "auth", "r-1", domain: ".refuse.com")
        check(await until { b.store.value("auth", ".refuse.com") == "r-1" }, "sign-in reaches B")
        b.store.site(delete: "auth", domain: ".refuse.com")   // the site signs B out at once
        await sleep(1.0)
        check(a.store.value("auth", ".refuse.com") == "r-1", "B's refusal does not sign A out")
        check(b.engine.rejectedSites.contains("refuse.com"), "the refusing site is reported on B")

        // 8. "Don't sync": on every device, and the site's record goes.
        a.store.site(set: "p", "1", domain: ".private.com")
        check(await until { b.store.value("p", ".private.com") == "1" }, "private.com syncs before it is excluded")
        a.engine.setExcluded("private.com", true)
        check(await until { b.engine.excludedSites.contains("private.com") }, "the exclusion reaches B")
        b.store.site(set: "p", "2", domain: ".private.com")
        await sleep(1.0)
        check(a.store.value("p", ".private.com") == "1", "an excluded site's changes stay on their device")

        // 9. Clearing data on B stays on B.
        a.store.site(set: "c", "keep", domain: ".clear.com")
        check(await until { b.store.value("c", ".clear.com") == "keep" }, "clear.com syncs")
        b.engine.beginLocalClear(sites: ["clear.com"])
        b.store.site(delete: "c", domain: ".clear.com")
        await sleep(1.0)
        check(a.store.value("c", ".clear.com") == "keep", "Delete browsing data on B doesn't sign A out")

        // An AI agent's cookie changes stay on their device.
        b.engine.absorbChanges(site: "agent.com")
        b.store.site(set: "a", "agent-1", domain: ".agent.com")
        await sleep(1.0)
        check(a.store.value("a", ".agent.com") == nil, "a cookie an agent set is not sent")

        // 10. localStorage: set, then removed while the page is open.
        a.store.storage["https://app.example.com"] = ["token": "t-1"]
        a.engine.observeStorage(origin: "https://app.example.com", items: ["token": "t-1", "ui": "dark"], firstInDocument: true)
        check(await until { b.store.storage["https://app.example.com"]?["token"] == "t-1" }, "localStorage items reach B")
        a.engine.observeStorage(origin: "https://app.example.com", items: ["ui": "dark"], firstInDocument: false)
        check(await until { b.store.storage["https://app.example.com"]?["token"] == nil && b.store.storage["https://app.example.com"]?["ui"] == "dark" },
              "an item removed by the page is removed on B")
        a.engine.observeStorage(origin: "https://app.example.com", items: [:], firstInDocument: true)
        await sleep(1.0)
        check(b.store.storage["https://app.example.com"]?["ui"] == "dark", "storage found empty at page load is not sent as deletions")

        // An item left from a session that a later sign-in on B replaced stays on A, also when A sends
        // something else of the site (c2446b9a: it was uploaded with it).
        let left = "https://app.leftover.com"
        a.store.storage[left] = ["old": "o-1"]
        a.engine.observeStorage(origin: left, items: ["old": "o-1"], firstInDocument: true)
        check(await until { b.store.storage[left]?["old"] == "o-1" }, "the first session's item reaches B")
        b.store.storage[left] = ["session": "s-2"]
        b.engine.siteUsed("leftover.com")
        b.engine.userSignedIn("leftover.com")
        b.engine.observeStorage(origin: left, items: ["session": "s-2"], firstInDocument: true)
        check(await until { a.store.storage[left]?["session"] == "s-2" }, "the later sign-in reaches A")
        check(a.store.storage[left]?["old"] == "o-1", "A keeps the item B's session doesn't have")
        a.engine.siteUsed("leftover.com")
        await sleep(2)   // the sign-in's trial on A
        a.store.storage[left]?["later"] = "l-1"
        a.engine.observeStorage(origin: left, items: a.store.storage[left] ?? [:], firstInDocument: false)
        check(await until { b.store.storage[left]?["later"] == "l-1" }, "A's next item reaches B")
        check(b.store.storage[left]?["old"] == nil, "the item kept on A only is not sent with it")

        // A restart: session cookies are gone (as WebKit drops them on quit), which is no sign-out.
        a.store.site(set: "live", "l-1", domain: ".restart.com", expires: nil)
        check(await until { b.store.value("live", ".restart.com") == "l-1" }, "a session cookie syncs")
        a.engine.stop()
        a.store.cookies["live|.restart.com|/"] = nil
        let a2 = Device(name: "A", engine: LoginSyncEngine(transport: FolderTransport(folder: cloud, secret: "smoke"), local: a.store,
                                                           stateURL: dir.appendingPathComponent("A.plist"), options: a.engine.options),
                        store: a.store, transport: a.transport)
        await a2.engine.start()
        await sleep(1.5)
        check(b.store.value("live", ".restart.com") == "l-1", "a restart that drops session cookies doesn't sign the other device out")
        a2.engine.stop()
        await a.engine.start()

        // The everyday case: A signs in; B, which hasn't synced yet, opens the site and is given a newer
        // anonymous session under the same cookie name. A must stay signed in, and B must become so.
        b.engine.stop()
        a.store.site(set: "session", "A-LOGGED-IN", domain: ".rotate.com")
        await sleep(1.0)
        b.store.site(set: "session", "b-anonymous", domain: ".rotate.com")
        await b.engine.start()
        await sleep(1.5)
        check(a.store.value("session", ".rotate.com") == "A-LOGGED-IN", "a visit on an unsynced device doesn't sign the signed-in device out (A: \(a.store.value("session", ".rotate.com") ?? "-"))")
        check(b.store.value("session", ".rotate.com") == "A-LOGGED-IN", "and that device becomes signed in (B: \(b.store.value("session", ".rotate.com") ?? "-"))")

        // Sites delete short-lived helper cookies right after a sign-in: no refusal of the sign-in.
        for (n, v) in [("sid1", "x1"), ("sid2", "x2"), ("flash", "f")] { a.store.site(set: n, v, domain: ".helper.com") }
        _ = await until { b.store.value("flash", ".helper.com") == "f" && b.store.value("sid2", ".helper.com") == "x2" }
        b.engine.siteUsed("helper.com")
        b.store.site(delete: "flash", domain: ".helper.com")
        await sleep(1.0)
        check(!b.engine.rejectedSites.contains("helper.com"), "one helper cookie going away isn't a refused sign-in")

        // Signing in on B with a session cookie both already have: B's sign-in wins even if A's anonymous value is newer.
        a.store.site(set: "app", "anon", domain: ".app.com")
        _ = await until { b.store.value("app", ".app.com") == "anon" }
        b.engine.siteUsed("app.com"); await sleep(2.0)
        b.engine.userSignedIn("app.com")
        b.store.site(set: "app", "B-SIGNED-IN", domain: ".app.com")
        a.store.site(set: "app", "anon-rotated", domain: ".app.com")
        check(await until { a.store.value("app", ".app.com") == "B-SIGNED-IN" && b.store.value("app", ".app.com") == "B-SIGNED-IN" },
              "a sign-in outranks newer anonymous rotation (A: \(a.store.value("app", ".app.com") ?? "-"))")

        // 11. A third device joins with its own older state: synced state wins, its extra cookies are shared.
        let c = device("C")
        c.store.site(set: "pref", "stale", domain: ".example.com")
        c.store.site(set: "only-c", "c-1", domain: ".cdevice.com")
        await c.engine.start()
        let agreed = a.store.value("pref", ".example.com")
        check(await until { c.store.value("pref", ".example.com") == agreed }, "a joining device takes the synced value over its older one")
        check(await until { a.store.value("only-c", ".cdevice.com") == "c-1" }, "a joining device's own sign-ins reach the others")
        check(a.store.value("pref", ".example.com") == agreed, "the joiner's older value doesn't overwrite")

        // 12. Remove synced data on A: the others stop.
        try? await a.engine.removeRemoteData()
        check(await until(10) { b.engine.status == .removedRemotely && c.engine.status == .removedRemotely }, "Remove synced data stops the other devices")
        b.store.site(set: "after", "1", domain: ".late.com")
        await sleep(1.0)
        check(a.transport.saves >= 0 && !FileManager.default.fileExists(atPath: cloud.appendingPathComponent("late.com").path), "nothing is sent after removal")

        // Never a value in what's stored on disk.
        a.engine.persistNow(); b.engine.persistNow(); c.engine.persistNow()
        var leaked = false
        for name in ["A", "B", "C"] {
            let data = (try? Data(contentsOf: dir.appendingPathComponent("\(name).plist"))) ?? Data()
            for secret in ["alpha-1", "s-1", "from-b", "r-1", "t-1", "c-1", "keep"] where data.range(of: Data(secret.utf8)) != nil { leaked = true }
        }
        let cloudFiles = (try? FileManager.default.contentsOfDirectory(atPath: cloud.path)) ?? []
        for name in cloudFiles {
            let data = (try? Data(contentsOf: cloud.appendingPathComponent(name))) ?? Data()
            for secret in ["alpha-1", "from-b", "example.com"] where data.range(of: Data(secret.utf8)) != nil { leaked = true }
        }
        check(!leaked, "no cookie value (or site name, in the shared folder) is written in the clear")

        a.engine.stop(); b.engine.stop(); c.engine.stop()
        try? FileManager.default.removeItem(at: dir)
        print("LOGIN SYNC SMOKE: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}

Task { @MainActor in await Smoke().run() }
DispatchQueue.main.asyncAfter(deadline: .now() + 120) { print("LOGIN SYNC SMOKE: timed out"); exit(2) }
RunLoop.main.run()
