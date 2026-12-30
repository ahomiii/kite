import AppKit
import CryptoKit
import LoginSyncKit
import WebKit

/// Keeps the user signed in across engines (docs/chromium-engine.md, "Logins"): the profile's WebKit cookie jar
/// (`Profiles.dataStore`) and its Chromium profile's jar hold the same cookies while Chromium runs.
///
/// - **Moving over.** The first time Chromium runs for a Kite profile, every WebKit cookie is copied into the
///   Chromium profile, so nobody is signed out by switching the mode; Chromium tabs that opened a site before its
///   cookies arrived reload once.
/// - **Only when Kite switches engines.** The jars are brought together only where a sign-in crosses from one engine
///   to the other, never on a timer: when Chromium starts (catching up on what WebKit mode changed), when a tab
///   moves to the other engine (`Tab.switchEngine`: only that site's cookies, before its page loads), when the
///   mode or a per-site engine choice changes (everything, so the next engine has it), and when LoginSync reads or
///   writes the jar (another device's sign-in reaches Chromium; Chromium's sign-ins reach LoginSync).
/// - **Only the difference.** Each run compares both jars with what they last agreed on (`known`: a hash of each
///   cookie's name, domain and path, with a hash of its value and attributes; never the values themselves) and only
///   copies or deletes what changed on one side. Running it again changes nothing. A Chromium profile found empty
///   (its data deleted) counts as new: it gets the WebKit cookies again, and no WebKit cookie is deleted for it.
///   The hidden tab it reads Chromium's jar through closes 30 s after a run.
/// - **A cookie that is missing is not a sign-out.** It counts as one only where the user was on the site in that
///   engine lately (`visits`), cleared data, or LoginSync removed it. Otherwise the engine lost it by itself (WebKit's
///   tracking prevention expires cookies of sites not used in WebKit, a session cookie went with the last quit, the
///   engine refused the copy) and it is put back from the other jar. Where both jars changed a cookie, the engine the
///   tab leaves, else the one the site was last used in, wins; a copy that only expires sooner never replaces one.
/// - **Site storage crosses too.** A page switched to the other engine takes its origin's localStorage along
///   (`PageStorage`): many sites keep their sign-in there. IndexedDB stays behind.
///
/// Only the normal profile: private windows have their own WebKit store and Chromium's off-the-record profile, and
/// nothing of theirs is read, kept or copied. Cookie values are never logged. Through DevTools on a hidden blank tab
/// of the normal profile (`Storage.getCookies`, `Network.setCookies`, `Network.deleteCookies`).
@MainActor
final class EngineLoginMigration: NSObject {
    static let shared = EngineLoginMigration()

    private var started = false
    private var runtime: ChromiumRuntime?
    /// Key hash → fingerprint hash of each cookie both jars held at the last run; nil before the first (no file).
    private var known: [String: String]?
    private var running = false
    private var again = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var pending: DispatchWorkItem?
    private var tab: ACTab?
    private var idleClose: DispatchWorkItem?
    /// Hosts the queued run is limited to (nil: everything).
    private var scope: Set<String>? = []
    /// Which DevTools method reads the whole jar on this engine.
    private var readMethod: String?
    /// Engine and hashed site → when the user was last on it there (seconds since 1970): `visitKey`. Kept with `known`.
    private var visits: [String: Double] = [:]
    /// How long a visit (or cleared data) lets a missing cookie count as deleted.
    private nonisolated static let trustedFor: Double = 86400
    /// Hashed origin → hashed names of the localStorage items both engines last agreed on.
    private var agreedStorage: [String: [String]] = [:]
    /// Session cookies went with the last quit: until the first run is over, a missing one was not deleted.
    private var freshLaunch = true
    /// The engine a switching tab leaves: its side wins in the next run.
    private var leaving: EngineMode.Engine?
    private var saving: DispatchWorkItem?

    /// Counts of the last run (ChromiumLoginSelfTest, the log).
    struct Counts: Equatable, CustomStringConvertible {
        var toEngine = 0, toWebKit = 0, deletedInEngine = 0, deletedInWebKit = 0
        var description: String { "→Chromium \(toEngine), →WebKit \(toWebKit), deleted in Chromium \(deletedInEngine), in WebKit \(deletedInWebKit)" }
    }
    private(set) var lastCounts = Counts()
    private(set) var runs = 0
    /// Set when the first run (moving the WebKit cookies over) has finished.
    private(set) var movedOver = false

    var stateFile: URL { EngineStore.userDataDirectory.appendingPathComponent("Kite Logins.json") }

    private static let enabled = !Bench.enabled && !LaunchArguments.bool("KiteNoEngineLoginMigration")

    // MARK: Start

    func start(_ runtime: ChromiumRuntime) {
        guard Self.enabled, !started, runtime.isStarted, runtime.defaultProfile != nil else { return }
        started = true
        self.runtime = runtime
        let state = Self.load(stateFile)
        known = state?.known
        visits = (state?.visits ?? [:]).merging(visits) { max($0, $1) }.filter { $0.value > Date().timeIntervalSince1970 - Self.trustedFor }
        agreedStorage = state?.storage ?? [:]
        // The engine mode or a per-site engine choice changed: the engine pages open in next gets every sign-in.
        NotificationCenter.default.addObserver(forName: EngineMode.didChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { EngineLoginMigration.shared.schedule(after: 0) }
        }
        schedule(after: 0)   // Chromium started: catch up on what WebKit changed
    }

    /// What a page leaving for the other engine had in its origin's localStorage.
    struct PageStorage: Sendable { let origin: String, items: [String: String] }

    /// `Tab.switchEngine`: a tab moves `url`'s site from `leaving` to the other engine. Brings that site's cookies
    /// together (only its domains) and hands over `storage` before the page loads; returns after at most `timeout`
    /// seconds. When that was too short, the task it returns says later whether something still arrived (the page then
    /// loaded without it). Everything else follows in a full run a little later: sign-in domains the page goes through.
    @discardableResult
    func syncSite(_ url: URL, leaving: EngineMode.Engine? = nil, storage: PageStorage? = nil, timeout: TimeInterval = 2) async -> Task<Bool, Never>? {
        guard started, let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        pending?.cancel()
        pending = nil
        self.leaving = leaving
        let work = Task { () -> Bool in
            await self.sync(hosts: [host])
            let counts = self.lastCounts
            let moved = switch leaving {
            case .webkit: counts.toEngine + counts.deletedInEngine
            case .chromium: counts.toWebKit + counts.deletedInWebKit
            case nil: 0
            }
            var carried = false
            if let storage, let leaving { carried = await self.carry(storage, from: leaving) }
            if leaving != nil { self.schedule(after: 3) }
            return moved > 0 || carried
        }
        // Not a task group: that would wait for the work however long it takes.
        let inTime = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            var answered = false
            func answer(_ value: Bool) { if !answered { answered = true; done.resume(returning: value) } }
            Task { @MainActor in _ = await work.value; answer(true) }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { MainActor.assumeIsolated { answer(false) } }
        }
        return inTime ? nil : work
    }

    /// The localStorage of the page in `view`, when that page is on `url`'s origin.
    static func storage(of view: WKWebView, for url: URL) async -> PageStorage? {
        guard let origin = origin(of: url), let shown = view.url, Self.origin(of: shown) == origin else { return nil }
        // Large values are caches, not sign-ins.
        let script = """
            const out = {};
            for (let i = 0; i < localStorage.length; i++) {
              const k = localStorage.key(i), v = localStorage.getItem(k);
              if (v !== null && v.length < 200000) out[k] = v;
            }
            return out;
            """
        let items = await withCheckedContinuation { (done: CheckedContinuation<[String: String]?, Never>) in
            var answered = false
            func answer(_ value: [String: String]?) { if !answered { answered = true; done.resume(returning: value) } }
            Task { @MainActor in answer(try? await view.kiteCallAsync(script, world: PageWorld(FeatureWorld.world)) as? [String: String]) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { MainActor.assumeIsolated { answer(nil) } }   // a hung page
        }
        guard let items else { return nil }
        return PageStorage(origin: origin, items: items)
    }

    /// Writes a leaving page's localStorage to the other engine: what differs, and the items both had that the page
    /// has dropped since (a sign-out). Items only the other engine ever had stay.
    private func carry(_ storage: PageStorage, from leaving: EngineMode.Engine) async -> Bool {
        let key = Self.hash(storage.origin), agreed = Set(agreedStorage[key] ?? [])
        guard !storage.items.isEmpty || !agreed.isEmpty else { return false }
        let webKit = WebKitLocalStore(dataStore: Profiles.dataStore)
        let there = leaving == .webkit ? await engineStorage(origin: storage.origin) : await webKit.readStorage(origin: storage.origin)
        guard let there else { return false }
        let set = storage.items.filter { there[$0.key] != $0.value }
        let remove = there.keys.filter { storage.items[$0] == nil && agreed.contains(Self.hash($0)) }
        if !set.isEmpty || !remove.isEmpty {
            let done = leaving == .webkit ? await writeEngineStorage(origin: storage.origin, set: set, remove: remove)
                : await webKit.writeStorage(origin: storage.origin, set: set, remove: remove)
            guard done else { return false }
        }
        let names = storage.items.keys.map(Self.hash).sorted()
        if names != agreedStorage[key] {
            agreedStorage[key] = names.isEmpty ? nil : names
            saveSoon()
        }
        return !set.isEmpty || !remove.isEmpty
    }

    // MARK: Where a site was last used

    /// A page of `url`'s site opened in a normal window: what its cookies do there from now on is the user's doing.
    func visited(_ url: URL?, in engine: EngineMode.Engine) {
        guard Self.enabled, let url, let host = url.host, url.scheme == "https" || url.scheme == "http" else { return }
        note(site: SiteOrigin.registrable(host), in: engine)
    }

    /// The user cleared data, or LoginSync applied another device's change: missing and changed cookies of these
    /// sites (nil: all) are meant to be so. `follow`: the other engine is brought in line shortly.
    func changedOnPurpose(sites: Set<String>?, in engines: [EngineMode.Engine] = [.webkit], follow: Bool = false) {
        guard Self.enabled else { return }
        for engine in engines { for site in sites ?? ["*"] { note(site: site.lowercased(), in: engine) } }
        if follow { schedule(after: 5) }
    }

    private func note(site: String, in engine: EngineMode.Engine) {
        let key = Self.visitKey(site, engine), now = Date().timeIntervalSince1970
        let known = visits[key]
        visits[key] = now
        if known.map({ now - $0 > 600 }) ?? true { saveSoon() }
    }

    private nonisolated static func visitKey(_ site: String, _ engine: EngineMode.Engine) -> String {
        (engine == .chromium ? "c" : "w") + hash(site)
    }

    private func saveSoon() {
        guard started, known != nil, saving == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.saving = nil
                let file = self.stateFile, state = self.state
                Task.detached(priority: .utility) { Self.save(state, to: file) }
            }
        }
        saving = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    /// A full run `delay` seconds from now; one already due sooner stays.
    private func schedule(after delay: TimeInterval) {
        guard started else { return }
        scope = nil
        if let pending {
            guard delay == 0 else { return }
            pending.cancel()
        }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pending = nil
                Task { await self?.sync() }
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Runs now (after a run under way) and returns when both jars agree: LoginSync calls it before reloading a
    /// Chromium tab for another device's sign-in and before reading the jar, the self-test between its steps.
    func pushToEngine() async {
        guard started else { return }
        pending?.cancel()
        pending = nil
        await sync(hosts: nil)
    }

    // MARK: A run

    /// `hosts`: only cookies those hosts send or receive (nil: all). Runs asked for while one is under way are
    /// joined into the next one.
    private func sync(hosts: Set<String>? = nil) async {
        if let hosts, let queued = scope { scope = queued.union(hosts) } else { scope = nil }
        if running {
            again = true
            await withCheckedContinuation { waiters.append($0) }
            return
        }
        running = true
        repeat {
            again = false
            let hosts = scope
            scope = []
            await runOnce(hosts: hosts)
        } while again
        running = false
        let done = waiters
        waiters.removeAll()
        for waiter in done { waiter.resume() }
        scheduleTabClose()
    }

    private func runOnce(hosts: Set<String>?) async {
        // The first run, or an empty Chromium profile, always covers everything.
        let hosts = known == nil ? nil : hosts
        let leaving = self.leaving
        self.leaving = nil
        let webKit = await allWebKitCookies()
        guard let engine = await allEngineCookies() else { return }
        let jars = Jars(webKit: webKit, engine: engine, known: known, hosts: hosts,
                        visits: visits, leaving: leaving, freshLaunch: freshLaunch, now: Date().timeIntervalSince1970)
        // Hashing every cookie of both jars takes over 100 ms on a jar of 1,200, and LoginSync asks after every cookie
        // change: never on the main thread.
        guard var plan = await Task.detached(priority: .userInitiated, operation: { Self.compare(jars) }).value else { return await runOnce(hosts: nil) }
        let firstRun = known == nil
        var counts = Counts()
        counts.toEngine = await setEngineCookies(plan.toEngine)
        counts.deletedInEngine = await deleteEngineCookies(plan.deleteInEngine)
        counts.toWebKit = await setWebKitCookies(plan.toWebKit)
        counts.deletedInWebKit = await deleteWebKitCookies(plan.deleteInWebKit)
        // A copy the other jar refused must not pass for one deleted there later: only what arrived is agreed on.
        if !plan.toEngine.isEmpty, let now = await allEngineCookies() {
            let there = Set(now.map { Self.keyHash($0) })
            for cookie in plan.toEngine where !there.contains(Self.keyHash(cookie)) { plan.known[Self.keyHash(cookie)] = nil }
        }
        if !plan.toWebKit.isEmpty {
            let there = Set(await allWebKitCookies().map { Self.keyHash($0) })
            for cookie in plan.toWebKit where !there.contains(Self.keyHash(cookie)) { plan.known[Self.keyHash(cookie)] = nil }
        }
        if hosts == nil { freshLaunch = false }
        if plan.known != known {
            known = plan.known
            let file = stateFile, state = self.state
            await Task.detached(priority: .utility) { Self.save(state, to: file) }.value
        }
        lastCounts = counts
        runs += 1
        if counts != Counts() {
            NSLog("Kite: engine logins \(firstRun ? "moved over" : hosts == nil ? "synced" : "synced for a site"): \(counts)")
        }
        if firstRun {
            movedOver = true
            reloadTabsSignedInMeanwhile(domains: plan.toEngine.map(\.domain))
        }
    }

    /// What `compare` reads: cookies never change, and the dictionaries are DevTools' JSON answer.
    private struct Jars: @unchecked Sendable {
        let webKit: [HTTPCookie], engine: [[String: Any]], known: [String: String]?, hosts: Set<String>?
        let visits: [String: Double], leaving: EngineMode.Engine?, freshLaunch: Bool, now: Double
    }
    /// What a run has to copy and delete, and what both jars agree on afterwards.
    private struct Plan: @unchecked Sendable {
        var toEngine: [HTTPCookie], toWebKit: [HTTPCookie], deleteInEngine: [[String: Any]], deleteInWebKit: [HTTPCookie]
        var known: [String: String]
    }

    /// The differences between the jars; nil when a limited run meets an empty Chromium profile (it gets everything).
    private nonisolated static func compare(_ jars: Jars) -> Plan? {
        let hosts = jars.hosts
        func inScope(_ domain: String) -> Bool {
            guard let hosts else { return true }
            let domain = (domain.hasPrefix(".") ? String(domain.dropFirst()) : domain).lowercased()
            return hosts.contains { $0 == domain || $0.hasSuffix("." + domain) || domain.hasSuffix("." + $0) }
        }
        var webKitByKey: [String: HTTPCookie] = [:]
        for cookie in jars.webKit where Self.isLive(cookie) && inScope(cookie.domain) { webKitByKey[Self.keyHash(cookie)] = cookie }
        var engineByKey: [String: [String: Any]] = [:]
        var engineIsEmpty = true
        for cookie in jars.engine where Self.isMirrored(cookie) {
            engineIsEmpty = false
            if inScope(cookie["domain"] as? String ?? "") { engineByKey[Self.keyHash(cookie)] = cookie }
        }
        if engineIsEmpty, hosts != nil { return nil }

        // An empty Chromium profile (new, or its data deleted) gets everything again; nothing in WebKit is deleted for it.
        var known = (engineIsEmpty ? nil : jars.known) ?? [:]
        // A run limited to some sites compares only their keys; `known` keeps every other key as it was.
        let considered: Set<String>? = hosts == nil ? nil : Set(webKitByKey.keys).union(engineByKey.keys)
        var toEngine: [HTTPCookie] = [], toWebKit: [HTTPCookie] = []
        var deleteInEngine: [[String: Any]] = [], deleteInWebKit: [HTTPCookie] = []

        // When the user was last on a cookie's site in each engine (0: not lately).
        var sites: [String: (webKit: Double, engine: Double)] = [:]
        func lastUse(_ domain: String) -> (webKit: Double, engine: Double) {
            if let found = sites[domain] { return found }
            let site = SiteOrigin.registrable(domain.hasPrefix(".") ? String(domain.dropFirst()) : domain)
            func at(_ engine: EngineMode.Engine) -> Double {
                let time = max(jars.visits[visitKey(site, engine)] ?? 0, jars.visits[visitKey("*", engine)] ?? 0)
                return time > jars.now - trustedFor ? time : 0
            }
            let use = (webKit: at(.webkit), engine: at(.chromium))
            sites[domain] = use
            return use
        }
        for key in Set(webKitByKey.keys).union(engineByKey.keys) {
            let w = webKitByKey[key], c = engineByKey[key], last = known[key]
            switch (w, c) {
            case let (w?, c?):
                let fw = Self.fingerprint(w), fc = Self.fingerprint(c)
                guard fw != fc else { known[key] = fw; continue }
                func keepWebKit() { toEngine.append(w); known[key] = fw }
                func keepEngine() { if let cookie = Self.httpCookie(c) { toWebKit.append(cookie); known[key] = fc } }
                if Self.fingerprint(w, expiry: false) == Self.fingerprint(c, expiry: false) {
                    // One sign-in, two ends. WebKit cuts cookies set by scripts to 7 days, Chromium all to 400.
                    let ends = (w: Self.expiry(w), c: Self.expiry(c))
                    if ends.c > ends.w { keepEngine() }
                    else if ends.c < jars.now + 390 * 86400 { keepWebKit() }
                    else { known[key] = fc }
                    continue
                }
                let inWebKit = last != fw, inEngine = last != fc
                if inWebKit != inEngine { if inWebKit { keepWebKit() } else { keepEngine() } }
                else if let leaving = jars.leaving { if leaving == .webkit { keepWebKit() } else { keepEngine() } }
                else {
                    let use = lastUse(w.domain)
                    // Never seen before and used in neither (moving over): WebKit's. Else where the site was used last.
                    if use.webKit == use.engine ? last == nil : use.webKit > use.engine { keepWebKit() } else { keepEngine() }
                }
            case let (w?, nil):
                let fw = Self.fingerprint(w)
                let lost = jars.freshLaunch && w.expiresDate == nil
                let deleted = last != nil && !lost && lastUse(w.domain).engine > 0 && (last == fw || jars.leaving == .chromium)
                if deleted { deleteInWebKit.append(w); known[key] = nil }   // signed out in Chromium
                else { toEngine.append(w); known[key] = fw }                // new in WebKit, or Chromium lost it
            case let (nil, c?):
                let fc = Self.fingerprint(c)
                let lost = jars.freshLaunch && Self.expiry(c) == 0
                let deleted = last != nil && !lost && lastUse(c["domain"] as? String ?? "").webKit > 0 && (last == fc || jars.leaving == .webkit)
                if deleted { deleteInEngine.append(c); known[key] = nil }   // signed out in WebKit
                else if let cookie = Self.httpCookie(c) { toWebKit.append(cookie); known[key] = fc }
                else { known[key] = nil }   // WebKit can't hold it: Chromium's alone
            case (nil, nil):
                known[key] = nil
            }
        }
        // Keys gone from both jars (expired, deleted on both sides). A limited run can't tell for keys outside it.
        if considered == nil {
            for key in known.keys where webKitByKey[key] == nil && engineByKey[key] == nil { known[key] = nil }
        }
        return Plan(toEngine: toEngine, toWebKit: toWebKit, deleteInEngine: deleteInEngine, deleteInWebKit: deleteInWebKit, known: known)
    }

    /// The first run: Chromium tabs of the normal windows that opened a site whose cookies only just arrived reload
    /// (once, after the move; they loaded signed out).
    private func reloadTabsSignedInMeanwhile(domains: [String]) {
        guard !domains.isEmpty else { return }
        let hosts = Set(domains.map { $0.hasPrefix(".") ? String($0.dropFirst()) : $0 }.map { $0.lowercased() })
        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] where !controller.model.isPrivate {
            for tab in controller.model.allTabs {
                guard let view = tab.webView as? ChromiumWebView, !view.isPrivatePage, let host = view.url?.host?.lowercased(),
                      hosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { continue }
                tab.reload()
            }
        }
    }

    // MARK: WebKit

    private func allWebKitCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            Profiles.dataStore.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
    }

    private func setWebKitCookies(_ cookies: [HTTPCookie]) async -> Int {
        let store = Profiles.dataStore.httpCookieStore
        for cookie in cookies {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in store.setCookie(cookie) { continuation.resume() } }
        }
        return cookies.count
    }

    private func deleteWebKitCookies(_ cookies: [HTTPCookie]) async -> Int {
        let store = Profiles.dataStore.httpCookieStore
        for cookie in cookies {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in store.delete(cookie) { continuation.resume() } }
        }
        return cookies.count
    }

    // MARK: Chromium (DevTools on a hidden tab of the normal profile)

    private func devTools(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        guard let tab = toolsTab() else { throw PageScriptError.failed("no tab for DevTools") }
        return try await withCheckedThrowingContinuation { continuation in
            guard let call = tab.devToolsCall else { continuation.resume(throwing: PageScriptError.unsupported("DevTools calls")); return }
            call(method, params, 15) { result, error in
                if let error { continuation.resume(throwing: PageScriptError.failed(error)) }
                else { continuation.resume(returning: result ?? [:]) }
            }
        }
    }

    private func toolsTab() -> ACTab? {
        idleClose?.cancel()
        if let tab, tab.closed != true { return tab }
        tab = runtime?.openHiddenTab("about:blank")
        return tab
    }

    private func scheduleTabClose() {
        idleClose?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.running else { return }
                self.tab?.close?()
                self.tab = nil
            }
        }
        idleClose = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: work)
    }

    private func allEngineCookies() async -> [[String: Any]]? {
        for method in [readMethod].compactMap({ $0 }) + ["Storage.getCookies", "Network.getAllCookies"] {
            if let result = try? await devTools(method, [:]), let cookies = result["cookies"] as? [[String: Any]] {
                readMethod = method
                return cookies
            }
        }
        NSLog("Kite: engine logins: couldn't read Chromium's cookies")
        return nil
    }

    private func setEngineCookies(_ cookies: [HTTPCookie]) async -> Int {
        var done = 0
        var batch: [[String: Any]] = []
        func flush() async {
            guard !batch.isEmpty else { return }
            if (try? await devTools("Network.setCookies", ["cookies": batch])) != nil {
                done += batch.count
            } else {
                // One the engine refuses (an attribute it doesn't take) fails the whole batch: one at a time then.
                for one in batch {
                    if let answer = try? await devTools("Network.setCookie", one), answer["success"] as? Bool != false { done += 1 }
                }
            }
            batch.removeAll()
        }
        for cookie in cookies {
            batch.append(Self.cookieParam(cookie))
            if batch.count == 100 { await flush() }
        }
        await flush()
        return done
    }

    private func deleteEngineCookies(_ cookies: [[String: Any]]) async -> Int {
        var done = 0
        for cookie in cookies {
            guard let name = cookie["name"] as? String, let domain = cookie["domain"] as? String else { continue }
            let params: [String: Any] = ["name": name, "domain": domain, "path": cookie["path"] as? String ?? "/"]
            if (try? await devTools("Network.deleteCookies", params)) != nil { done += 1 }
        }
        return done
    }

    // MARK: Cookies, both forms

    /// Not expired.
    nonisolated static func isLive(_ cookie: HTTPCookie) -> Bool {
        guard let expires = cookie.expiresDate else { return true }
        return expires > Date()
    }

    /// Chromium cookies the WebKit jar can hold: not partitioned (CHIPS: WebKit's API has no partition key), not expired.
    nonisolated static func isMirrored(_ cookie: [String: Any]) -> Bool {
        guard cookie["partitionKey"] == nil, cookie["name"] is String, cookie["domain"] is String else { return false }
        if cookie["session"] as? Bool != true, let expires = (cookie["expires"] as? NSNumber)?.doubleValue, expires > 0 {
            return expires > Date().timeIntervalSince1970
        }
        return true
    }

    nonisolated static func keyHash(_ cookie: HTTPCookie) -> String { hash(key(name: cookie.name, domain: cookie.domain, path: cookie.path)) }

    nonisolated static func keyHash(_ cookie: [String: Any]) -> String {
        hash(key(name: cookie["name"] as? String ?? "", domain: cookie["domain"] as? String ?? "", path: cookie["path"] as? String ?? "/"))
    }

    private nonisolated static func key(name: String, domain: String, path: String) -> String {
        "\(name)\u{1}\(domain.lowercased())\u{1}\(path.isEmpty ? "/" : path)"
    }

    /// Value and attributes as both engines report them alike: expiry in whole seconds, SameSite None and unset as one.
    nonisolated static func fingerprint(_ cookie: HTTPCookie, expiry: Bool = true) -> String {
        let sameSite: String = switch cookie.sameSitePolicy {
        case .some(.sameSiteLax): "l"
        case .some(.sameSiteStrict): "s"
        default: "n"
        }
        let expires = !expiry ? "" : cookie.expiresDate.map { String(Int64($0.timeIntervalSince1970.rounded(.down))) } ?? "session"
        return hash("\(cookie.value)\u{1}\(expires)\u{1}\(cookie.isSecure)\u{1}\(cookie.isHTTPOnly)\u{1}\(sameSite)")
    }

    nonisolated static func fingerprint(_ cookie: [String: Any], expiry: Bool = true) -> String {
        let sameSite: String = switch (cookie["sameSite"] as? String)?.lowercased() {
        case "lax": "l"
        case "strict": "s"
        default: "n"
        }
        let session = cookie["session"] as? Bool == true
        let seconds = (cookie["expires"] as? NSNumber)?.doubleValue ?? -1
        let expires = !expiry ? "" : session || seconds <= 0 ? "session" : String(Int64(seconds.rounded(.down)))
        let value = cookie["value"] as? String ?? ""
        return hash("\(value)\u{1}\(expires)\u{1}\(cookie["secure"] as? Bool == true)\u{1}\(cookie["httpOnly"] as? Bool == true)\u{1}\(sameSite)")
    }

    /// When a cookie ends, in seconds since 1970 (0: with the session).
    private nonisolated static func expiry(_ cookie: HTTPCookie) -> Double { cookie.expiresDate?.timeIntervalSince1970.rounded(.down) ?? 0 }
    private nonisolated static func expiry(_ cookie: [String: Any]) -> Double {
        cookie["session"] as? Bool == true ? 0 : max(0, ((cookie["expires"] as? NSNumber)?.doubleValue ?? 0).rounded(.down))
    }

    /// A WebKit cookie as DevTools' CookieParam. A host-only cookie (domain without a leading dot) goes by `url`:
    /// a `domain` makes Chromium store a domain cookie. WebKit's unset SameSite means None, Chromium's means Lax:
    /// set as None where Chromium allows it (secure cookies).
    static func cookieParam(_ cookie: HTTPCookie) -> [String: Any] {
        var param: [String: Any] = ["name": cookie.name, "value": cookie.value, "path": cookie.path.isEmpty ? "/" : cookie.path,
                                    "secure": cookie.isSecure, "httpOnly": cookie.isHTTPOnly]
        if cookie.domain.hasPrefix(".") {
            param["domain"] = cookie.domain
        } else {
            var parts = URLComponents()
            parts.scheme = cookie.isSecure ? "https" : "http"
            parts.host = cookie.domain
            parts.path = cookie.path.isEmpty ? "/" : cookie.path
            param["url"] = parts.url?.absoluteString ?? "\(cookie.isSecure ? "https" : "http")://\(cookie.domain)/"
        }
        if let expires = cookie.expiresDate { param["expires"] = expires.timeIntervalSince1970.rounded(.down) }
        switch cookie.sameSitePolicy {
        case .some(.sameSiteLax): param["sameSite"] = "Lax"
        case .some(.sameSiteStrict): param["sameSite"] = "Strict"
        default: if cookie.isSecure { param["sameSite"] = "None" }
        }
        return param
    }

    /// A DevTools cookie as a WebKit cookie (nil: not one HTTPCookie can carry).
    nonisolated static func httpCookie(_ cookie: [String: Any]) -> HTTPCookie? {
        guard let name = cookie["name"] as? String, let domain = cookie["domain"] as? String else { return nil }
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: cookie["value"] as? String ?? "", .domain: domain, .path: cookie["path"] as? String ?? "/",
        ]
        if cookie["secure"] as? Bool == true { properties[.secure] = "TRUE" }
        if cookie["httpOnly"] as? Bool == true { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        let seconds = (cookie["expires"] as? NSNumber)?.doubleValue ?? -1
        if cookie["session"] as? Bool != true, seconds > 0 {
            properties[.expires] = Date(timeIntervalSince1970: seconds.rounded(.down))
        } else {
            properties[.discard] = "TRUE"
        }
        switch (cookie["sameSite"] as? String)?.lowercased() {
        case "lax": properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax.rawValue
        case "strict": properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict.rawValue
        default: break
        }
        return HTTPCookie(properties: properties)
    }

    private nonisolated static func hash(_ text: String) -> String {
        // By hand: String(format:) took most of a run.
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: SHA256.hash(data: Data(text.utf8)).prefix(16).flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
    }

    // MARK: State

    /// The state file: hashes and times only.
    private struct State: Sendable { var known: [String: String], visits: [String: Double], storage: [String: [String]] }
    private var state: State { State(known: known ?? [:], visits: visits, storage: agreedStorage) }

    private static func load(_ file: URL) -> State? {
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let known = object["known"] as? [String: String] else { return nil }
        return State(known: known, visits: object["visits"] as? [String: Double] ?? [:], storage: object["storage"] as? [String: [String]] ?? [:])
    }

    private nonisolated static func save(_ state: State, to file: URL) {
        let object: [String: Any] = ["version": 1, "known": state.known, "visits": state.visits, "storage": state.storage]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    // MARK: Site storage (LoginSync)

    /// An origin's localStorage in the Chromium profile ("https://example.com"; nil when it couldn't be read).
    func engineStorage(origin: String) async -> [String: String]? {
        guard started else { return nil }
        defer { scheduleTabClose() }
        guard let result = try? await storageCall("DOMStorage.getDOMStorageItems", origin: origin, [:]),
              let entries = result["entries"] as? [[String]] else { return nil }
        var items: [String: String] = [:]
        for entry in entries where entry.count == 2 { items[entry[0]] = entry[1] }
        return items
    }

    /// Sets and removes items of an origin's localStorage in the Chromium profile; false when it couldn't.
    func writeEngineStorage(origin: String, set: [String: String], remove: [String]) async -> Bool {
        guard started else { return false }
        defer { scheduleTabClose() }
        do {
            for key in remove { _ = try await storageCall("DOMStorage.removeDOMStorageItem", origin: origin, ["key": key]) }
            for (key, value) in set { _ = try await storageCall("DOMStorage.setDOMStorageItem", origin: origin, ["key": key, "value": value]) }
            return true
        } catch {
            return false
        }
    }

    /// A DOMStorage call for `origin`'s localStorage. DevTools reaches a storage only through a frame of its origin:
    /// a Chromium tab of the normal windows showing the origin if there is one, otherwise the hidden tab, sent to
    /// the origin's /robots.txt first (one small request to the site, as the passkey relay's preparation makes).
    private func storageCall(_ method: String, origin: String, _ params: [String: Any]) async throws -> [String: Any] {
        var call = params
        call["storageId"] = ["storageKey": origin + "/", "isLocalStorage": true]
        if let view = Self.openTab(showing: origin) { return try await view.devTools(method, call, timeout: 10) }
        try await showInToolsTab(origin)
        return try await devTools(method, call)
    }

    private static func openTab(showing origin: String) -> ChromiumWebView? {
        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] where !controller.model.isPrivate {
            for tab in controller.model.allTabs {
                guard let view = tab.webView as? ChromiumWebView, !view.isPrivatePage, !view.isLoading,
                      let url = view.url, Self.origin(of: url) == origin else { continue }
                return view
            }
        }
        return nil
    }

    private static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", let host = url.host?.lowercased() else { return nil }
        let port = url.port.map { (scheme == "https" && $0 == 443) || (scheme == "http" && $0 == 80) ? "" : ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)"
    }

    private func showInToolsTab(_ origin: String) async throws {
        guard let tab = toolsTab() else { throw PageScriptError.failed("no tab for DevTools") }
        if let current = tab.url.flatMap(URL.init(string:)), Self.origin(of: current) == origin, tab.loading != true { return }
        tab.loadURL?(origin + "/robots.txt", userInitiated: false)
        let end = Date().addingTimeInterval(8)
        while Date() < end {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if tab.loading != true, let current = tab.url.flatMap(URL.init(string:)), Self.origin(of: current) == origin { return }
        }
        throw PageScriptError.failed("the site's document didn't load")
    }

    #if DEBUG
    /// ChromiumLoginSelfTest: the Chromium jar's cookies for `host` (name → value), read now.
    func engineCookiesForTesting(host: String) async -> [String: String] {
        var out: [String: String] = [:]
        for cookie in await allEngineCookies() ?? [] {
            let domain = (cookie["domain"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if domain == host, let name = cookie["name"] as? String { out[name] = cookie["value"] as? String ?? "" }
        }
        scheduleTabClose()
        return out
    }
    #endif
}

/// LoginSync's device side while Chromium runs: the WebKit jar (EngineLoginMigration copies it to Chromium and back),
/// and site storage from the engine the site opens in (`EngineMode.engine(for:)`), written to both, so a site that
/// moves between engines (a per-site choice, Automatic's streaming sites) finds it.
@MainActor
final class EngineAwareLocalStore: LoginSyncLocalStore {
    let webKit: WebKitLocalStore
    init(webKit: WebKitLocalStore) { self.webKit = webKit }

    var onCookiesChanged: (() -> Void)? {
        get { webKit.onCookiesChanged }
        set { webKit.onCookiesChanged = newValue }
    }
    /// Chromium's sign-ins reach LoginSync: the jars are brought together first (only what changed is copied).
    func allCookies() async -> [HTTPCookie] {
        await EngineLoginMigration.shared.pushToEngine()
        return await webKit.allCookies()
    }
    func setCookies(_ cookies: [HTTPCookie]) async {
        EngineLoginMigration.shared.changedOnPurpose(sites: Self.sites(cookies))
        await webKit.setCookies(cookies)
        await EngineLoginMigration.shared.pushToEngine()
    }
    func deleteCookies(_ cookies: [HTTPCookie]) async {
        EngineLoginMigration.shared.changedOnPurpose(sites: Self.sites(cookies))
        await webKit.deleteCookies(cookies)
        await EngineLoginMigration.shared.pushToEngine()
    }

    private static func sites(_ cookies: [HTTPCookie]) -> Set<String> {
        Set(cookies.map { SiteOrigin.registrable($0.domain.hasPrefix(".") ? String($0.domain.dropFirst()) : $0.domain) })
    }

    private func opensInEngine(_ origin: String) -> Bool { EngineMode.engine(for: URL(string: origin + "/")) == .chromium }

    func readStorage(origin: String) async -> [String: String]? {
        if opensInEngine(origin), let items = await EngineLoginMigration.shared.engineStorage(origin: origin) { return items }
        return await webKit.readStorage(origin: origin)
    }

    func writeStorage(origin: String, set: [String: String], remove: [String]) async -> Bool {
        let engine = await EngineLoginMigration.shared.writeEngineStorage(origin: origin, set: set, remove: remove)
        let webKit = await webKit.writeStorage(origin: origin, set: set, remove: remove)
        return opensInEngine(origin) ? engine : webKit
    }
}
