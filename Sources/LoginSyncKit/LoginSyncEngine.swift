import Foundation

/// Keeps a profile's logins (cookies and localStorage) the same on every device of the same
/// iCloud account. Platform-neutral: the app gives it the profile's store (`LoginSyncLocalStore`),
/// a transport, and how to find a host's registrable domain; it calls the engine when a page's
/// storage changed and before navigations.
///
/// How it stays correct:
/// * Every entry (cookie, storage item) carries the time it changed; a conflict is decided per
///   entry, last write wins, the same way on every device.
/// * What the device holds is compared with what it last saw (`SyncStateFile`, digests only):
///   only real changes are sent. Values another device sent are recorded as seen once applied,
///   with that device's time, so applying them never looks like a change here (no sync loops),
///   and a value this device's store won't take is remembered as such (`phantom`).
/// * A cookie that disappears is a sign-out (sent as a deletion) only when it disappears while
///   Kite watches: not at launch (session cookies), not when it expired, not in a clean-up that
///   removes several sites' cookies at once. A sign-in that arrives is on trial first: if the site
///   drops all its session cookies, it refused it, and stops syncing on this device instead.
/// * Clearing browsing data here (`localClear`) stays on this device.
@MainActor
public final class LoginSyncEngine: LoginSyncTransportDelegate {
    public struct Options {
        /// Registrable domain ("eTLD+1") of a host.
        public var siteOf: (String) -> String
        /// Sync cookies of localhost, IP addresses and .local hosts (tests only).
        public var allowLocalHosts = false
        public var now: () -> Date = Date.init
        /// A sign-in from another device that the site removes before it was used, or within this
        /// time of its first use (the first page load of the site after it arrived), was refused.
        public var rejectionWindow: TimeInterval = 45
        /// How long an applied sign-in is watched for a refusal at most.
        public var rejectionWatch: TimeInterval = 600
        /// A change that removes cookies of this many sites at once is a clean-up, not sign-outs.
        public var massDeletionSites = 5
        public var tombstoneLifetime: TimeInterval = 30 * 86_400
        public var observeDelay: TimeInterval = 0.6
        public var sendDelay: TimeInterval = 1.5

        public init(siteOf: @escaping (String) -> String) { self.siteOf = siteOf }
    }

    /// The pseudo-site whose entries are the "don't sync" list (synced like any site).
    public static let settingsSite = "#settings"
    static let epoch = Date(timeIntervalSince1970: 0)

    public let transport: LoginSyncTransport
    public let local: LoginSyncLocalStore
    public var options: Options
    private let stateFile: StateFile<SyncStateFile>
    private var state: SyncStateFile

    public private(set) var status: LoginSyncStatus = .off
    public private(set) var isRunning = false
    /// Status changes (Settings).
    public var onStatusChange: ((LoginSyncStatus) -> Void)?
    /// Another device's changes were applied to a site; `signedIn`: something was added or changed.
    public var onApplied: ((_ site: String, _ signedIn: Bool) -> Void)?
    /// A site refused another device's sign-in on this device (it now stays local here).
    public var onRejected: ((String) -> Void)?
    /// The synced data was removed from the server: sync stopped here.
    public var onRemoteRemoved: (() -> Void)?
    /// Diagnostics: site names and counts only, never values.
    public var log: ((String) -> Void)?

    /// Statistics for tests and diagnostics.
    public private(set) var sentCount = 0
    public private(set) var appliedCount = 0

    private var storageCache: [String: [String: String]] = [:]
    private var remoteCache: [String: SitePayload] = [:]
    /// Sign-ins from other devices on trial: the session cookies that arrived, and the first page load since.
    private var trials: [String: (at: Date, keys: Set<String>, firstUse: Date?)] = [:]
    private var dirtyGeneration: [String: Int] = [:]
    private var generation = 0
    private var observeTask: DispatchWorkItem?
    private var sendTask: DispatchWorkItem?
    private var saveTask: DispatchWorkItem?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var receiving: Set<String> = []
    private var fetchStarted: Date?
    private var idleWaiters: [(id: Int, continuation: CheckedContinuation<Void, Never>)] = []

    public init(transport: LoginSyncTransport, local: LoginSyncLocalStore, stateURL: URL?, options: Options) {
        self.transport = transport
        self.local = local
        self.options = options
        stateFile = SyncStatePreload.file(stateURL)
        state = stateFile.load().flatMap { $0.salt.count >= 16 ? $0 : nil } ?? .fresh()
        transport.delegate = self
        if state.removedRemotely { status = .removedRemotely }
    }

    // MARK: Lifecycle

    public var lastSync: Date? { state.lastSync }
    public var wasRemovedRemotely: Bool { state.removedRemotely }

    /// Starts syncing: records what the device has (at launch a cookie that is gone, such as a
    /// session cookie, is no sign-out; before the first sync everything here is older than what
    /// iCloud has), fetches, then sends what is new.
    public func start() async {
        guard !isRunning else { return }
        isRunning = true
        state.removedRemotely = false
        setStatus(.starting)
        await transport.start()
        guard isRunning else { return }
        await locked { _ = await self.observeCookiesLocked(mode: self.state.joined ? .launch : .join) }
        local.onCookiesChanged = { [weak self] in
            guard let self else { return }
            self.sendJar = nil
            let now = self.options.now()
            if now > self.applyingUntil { self.noticed = now }   // not the engine's own writes
            self.scheduleObserve()
        }
        await fetch()
        guard isRunning else { return }
        state.joined = true
        persistSoon()
        if !state.dirty.isEmpty {
            transport.markChanged(state.dirty)
            await transport.sendChanges()
        }
        log?("started; \(state.sites.count) sites known, \(state.dirty.count) to send")
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        local.onCookiesChanged = nil
        observeTask?.cancel()
        sendTask?.cancel()
        sendJar = nil
        transport.stop()
        persistNow()
        setStatus(.off)
    }

    /// Fetches other devices' changes now (launch, app activation, push). `blocking`: navigations
    /// to synced sites wait for it (`isSettling`); a fetch a navigation itself asked for doesn't.
    public func fetch(blocking: Bool = true) async {
        guard isRunning else { return }
        if blocking { fetchStarted = options.now() }
        await transport.fetchChanges()
        if blocking { fetchStarted = nil }
        resumeIdleWaiters()
    }

    /// Sends pending changes now.
    public func flush() async {
        observeTask?.cancel()
        await locked { _ = await self.observeCookiesLocked(mode: .live) }
        if !state.dirty.isEmpty { transport.markChanged(state.dirty) }
        await transport.sendChanges()
    }

    /// Deletes everything synced from the server and stops syncing on this device.
    public func removeRemoteData() async throws {
        try await transport.deleteAll()
        stop()
        resetAfterRemoval()
        state.removedRemotely = false
        persistNow()
        setStatus(.off)
    }

    // MARK: Sites

    public func isLocalHost(_ site: String) -> Bool {
        site == "localhost" || site.hasSuffix(".local") || site.hasSuffix(".localhost") || !site.contains(".")
            || site.contains(":") || site.allSatisfy { $0.isNumber || $0 == "." }
    }

    public var excludedSites: [String] {
        (state.sites[Self.settingsSite] ?? [:]).filter { !$0.value.isTombstone }.keys
            .compactMap { $0.hasPrefix("x\u{1F}") ? String($0.dropFirst(2)) : nil }.sorted()
    }

    public var rejectedSites: [String] { state.rejected.keys.sorted() }

    public func isSynced(site: String) -> Bool {
        !site.isEmpty && (options.allowLocalHosts || !isLocalHost(site)) && state.rejected[site] == nil
            && state.sites[Self.settingsSite]?["x\u{1F}" + site].map({ !$0.isTombstone }) != true
    }

    /// Adds a site to (or removes it from) the "don't sync" list, on every device.
    public func setExcluded(_ site: String, _ excluded: Bool) {
        let site = site.lowercased()
        guard !site.isEmpty, site != Self.settingsSite else { return }
        let key = "x\u{1F}" + site
        var settings = state.sites[Self.settingsSite] ?? [:]
        settings[key] = BaselineEntry(digest: excluded ? "1" : nil, modified: options.now())
        state.sites[Self.settingsSite] = settings
        if excluded { forget(site: site, deleteRemote: true) }
        state.rejected[site] = nil
        markDirty([Self.settingsSite])
    }

    /// Lets a site that refused another device's sign-in sync again.
    public func retryRejected(_ site: String) {
        state.rejected[site] = nil
        persistSoon()
    }

    private func forget(site: String, deleteRemote: Bool) {
        state.sites[site] = nil
        state.dirty.remove(site)
        remoteCache[site] = nil
        trials[site] = nil
        state.signedIn[site] = nil
        state.accepted.remove(site)
        for origin in storageCache.keys where siteOfOrigin(origin) == site { storageCache[origin] = nil }
        if deleteRemote, isRunning { transport.delete(site: site) }
        persistSoon()
    }

    // MARK: Local changes

    enum ObserveMode { case join, launch, live, localClear }

    /// Data of these sites (nil: every site) is about to be cleared on this device only (Delete
    /// browsing data, Remove site data, a site's "Delete cookies"): for the next `duration` seconds
    /// what disappears there is recorded as deleted here (newer than older values from other
    /// devices) but never sent, and their localStorage is taken as cleared.
    public func beginLocalClear(sites: Set<String>?, duration: TimeInterval = 20) {
        let until = options.now().addingTimeInterval(duration)
        if let sites { for site in sites { clearing[site] = until } } else { clearingAll = until }
        guard isRunning else { return }
        Task { @MainActor in
            await self.locked {
                let now = self.options.now()
                for (site, entries) in self.state.sites where site != Self.settingsSite && (sites?.contains(site) ?? true) {
                    var entries = entries
                    for (key, entry) in entries where SyncKey.kind(of: key) == .localStorage && !entry.isTombstone {
                        entries[key] = BaselineEntry(digest: nil, modified: now, flags: .localOnly)
                    }
                    self.state.sites[site] = entries
                }
                for origin in self.storageCache.keys where sites?.contains(self.siteOfOrigin(origin)) ?? true {
                    self.storageCache[origin] = nil
                }
                self.persistSoon()
            }
        }
    }

    /// Something other than the user changes these sites' cookies for a while (an AI agent's
    /// tab or cookie tools): what changes there is recorded but never sent, and loses to any
    /// synced value.
    public func absorbChanges(site: String, duration: TimeInterval = 30) {
        absorbing[site] = options.now().addingTimeInterval(duration)
    }

    /// The user is on the site again: its changes are the user's and sync.
    public func endAbsorbing(site: String) {
        absorbing[site] = nil
    }

    private var clearing: [String: Date] = [:]
    private var clearingAll: Date?
    private var absorbing: [String: Date] = [:]

    private func isClearing(_ site: String, now: Date) -> Bool {
        (clearingAll.map { $0 > now } ?? false) || (clearing[site].map { $0 > now } ?? false)
    }

    private func isAbsorbing(_ site: String, now: Date) -> Bool { absorbing[site].map { $0 > now } ?? false }

    /// A page's localStorage as its own script read it (main frame, user tabs only).
    /// `firstInDocument`: the document's first report, where a missing item is no deletion
    /// (storage the system cleared while the site wasn't used isn't a sign-out to send).
    public func observeStorage(origin: String, items: [String: String], firstInDocument: Bool) {
        guard isRunning, let origin = Self.normalizedOrigin(origin) else { return }
        let site = siteOfOrigin(origin)
        guard isSynced(site: site) else { return }
        Task { @MainActor in
            await self.locked {
                self.storageCache[origin] = items
                let now = self.options.now()
                if self.onTrial(site, now: now) { return }   // reported again when the page is left
                var entries = self.state.sites[site] ?? [:]
                var changed = false
                var current: Set<String> = []
                for (name, value) in items {
                    let key = SyncKey.localStorage(origin: origin, key: name)
                    current.insert(key)
                    let digest = SyncDigest.salted(Data(value.utf8), salt: self.state.salt)
                    if let old = entries[key], old.digest == digest {
                        if old.flags.contains(.phantom) { entries[key]?.flags.remove(.phantom) }
                        continue
                    }
                    entries[key] = BaselineEntry(digest: digest, modified: self.state.joined ? now : Self.epoch,
                                                 flags: entries[key].map { $0.flags.intersection(.fresh) } ?? .fresh)
                    changed = true
                }
                let prefix = "l\u{1F}\(origin)\u{1F}"
                for (key, entry) in entries where key.hasPrefix(prefix) && !current.contains(key) && !entry.isTombstone
                    && !entry.flags.contains(.phantom) {
                    if firstInDocument { entries[key] = nil } else {
                        entries[key] = BaselineEntry(digest: nil, modified: now)
                        changed = true
                    }
                }
                self.state.sites[site] = entries.isEmpty ? nil : entries
                if changed { self.markDirty([site]) } else { self.persistSoon() }
            }
        }
    }

    private func scheduleObserve() {
        guard isRunning else { return }
        observeTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                Task { @MainActor in await self.locked { _ = await self.observeCookiesLocked(mode: .live) } }
            }
        }
        observeTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + options.observeDelay, execute: task)
    }

    private func scheduleSend() {
        guard isRunning else { return }
        sendTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                Task { @MainActor in await self.transport.sendChanges() }
            }
        }
        sendTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + options.sendDelay, execute: task)
    }

    private func markDirty(_ sites: Set<String>) {
        guard !sites.isEmpty else { return }
        generation += 1
        for site in sites { dirtyGeneration[site] = generation }
        state.dirty.formUnion(sites)
        persistSoon()
        guard isRunning else { return }
        transport.markChanged(sites)
        scheduleSend()
    }

    /// A cookie of the jar, with the digest of what it is (`PortableCookie.identityData`).
    private struct JarCookie: @unchecked Sendable {   // HTTPCookie never changes
        let cookie: HTTPCookie
        let portable: PortableCookie
        let digest: String
    }
    private typealias Jar = [String: [String: JarCookie]]

    /// The jar's cookies of synced sites, by site and key (expired ones left out). Every look reads
    /// them all, and converting and digesting thousands of cookies takes tens of milliseconds: not
    /// on the main thread.
    private func jar() async -> Jar {
        let cookies = Cookies(list: await local.allCookies()), now = options.now(), salt = state.salt
        let byHost = await Task.detached(priority: .userInitiated) { Self.convert(cookies.list, now: now, salt: salt) }.value
        var bySite: Jar = [:]
        for (host, found) in byHost {
            let site = site(ofHost: host)
            guard isSynced(site: site) else { continue }
            bySite[site, default: [:]].merge(found) { $1 }
        }
        return bySite
    }

    private struct Cookies: @unchecked Sendable { let list: [HTTPCookie] }

    private nonisolated static func convert(_ cookies: [HTTPCookie], now: Date, salt: Data) -> [String: [String: JarCookie]] {
        var byHost: [String: [String: JarCookie]] = [:]
        for cookie in cookies {
            let portable = PortableCookie(cookie)
            guard !portable.isExpired(at: now) else { continue }
            byHost[portable.host, default: [:]][portable.key] =
                JarCookie(cookie: cookie, portable: portable, digest: SyncDigest.salted(portable.identityData, salt: salt))
        }
        return byHost
    }

    /// `options.siteOf` runs on the main actor only (the public suffix list): once per host.
    private var siteOfHost: [String: String] = [:]
    private func site(ofHost host: String) -> String {
        if let site = siteOfHost[host] { return site }
        let site = options.siteOf(host)
        siteOfHost[host] = site
        return site
    }

    private static func significantExpiryChange(_ a: Double?, _ b: Double?) -> Bool {
        switch (a, b) {
        case (nil, nil): return false
        case (nil, _), (_, nil): return true
        case let (x?, y?): return abs(x - y) > 86_400
        }
    }

    /// Compares the jar with what was last seen and records the differences.
    @discardableResult
    private func observeCookiesLocked(mode: ObserveMode) async -> Jar {
        // A change counts from when WebKit reported it, not from this (delayed) look.
        let changedAt = mode == .live ? noticed : nil
        noticed = nil
        let jar = await jar()
        let now = options.now()
        let stamp = changedAt ?? now
        var mode = mode
        var changed: Set<String> = []
        let knownSites = Set(state.sites.keys).subtracting([Self.settingsSite])
        // Disappeared cookies, by site: several sites at once is a clean-up, not sign-outs.
        if mode == .live {
            var sitesLosing = 0
            for site in knownSites where isSynced(site: site) && !isClearing(site, now: now) && !isAbsorbing(site, now: now) {
                let current = jar[site] ?? [:]
                let losing = (state.sites[site] ?? [:]).contains { key, entry in
                    SyncKey.kind(of: key) == .cookie && !entry.isTombstone && !entry.flags.contains(.phantom)
                        && current[key] == nil && !(entry.expires.map { $0 <= now.timeIntervalSince1970 + 5 } ?? false)
                }
                if losing { sitesLosing += 1 }
            }
            if sitesLosing >= options.massDeletionSites {
                log?("cookies of \(sitesLosing) sites disappeared at once: treated as a clean-up on this device")
                mode = .localClear
            }
        }
        let globalMode = mode
        for site in knownSites.union(jar.keys) where isSynced(site: site) {
            var entries = state.sites[site] ?? [:]
            let current = jar[site] ?? [:]
            var siteChanged = false
            if globalMode == .live, !isClearing(site, now: now), onTrial(site, now: now), let trial = trials[site] {
                // All of the session cookies that arrived are gone: the site refused the sign-in. Anything else
                // waits until the trial is over, so a refusal never reaches the other devices.
                if !trial.keys.isEmpty, trial.keys.allSatisfy({ current[$0] == nil }) { reject(site) }
                continue
            }
            let absorbed = globalMode == .live && isAbsorbing(site, now: now)
            mode = globalMode == .live && isClearing(site, now: now) ? .localClear : globalMode
            for (key, item) in current {
                let digest = item.digest
                if let old = entries[key], old.digest == digest {
                    if Self.significantExpiryChange(old.expires, item.portable.expires) {
                        entries[key] = BaselineEntry(digest: digest, modified: absorbed ? old.modified : stamp, expires: item.portable.expires,
                                                     flags: absorbed ? old.flags : [])
                        siteChanged = siteChanged || !absorbed
                    } else if old.flags.contains(.phantom) {
                        entries[key]?.flags.remove(.phantom)
                    }
                    continue
                }
                if absorbed {
                    entries[key] = BaselineEntry(digest: digest, modified: Self.epoch, expires: item.portable.expires, flags: .localOnly)
                    continue
                }
                entries[key] = BaselineEntry(digest: digest, modified: mode == .join ? Self.epoch : stamp, expires: item.portable.expires,
                                             flags: entries[key].map { $0.flags.intersection(.fresh) } ?? .fresh)
                siteChanged = true
            }
            for (key, entry) in entries where SyncKey.kind(of: key) == .cookie && current[key] == nil
                && !entry.isTombstone && !entry.flags.contains(.phantom) {
                let expired = entry.expires.map { $0 <= now.timeIntervalSince1970 + 5 } ?? false
                switch mode {
                case .join, .launch:
                    entries[key] = nil
                case .localClear:
                    entries[key] = expired ? nil : BaselineEntry(digest: nil, modified: now, flags: .localOnly)
                case .live where absorbed:
                    entries[key] = expired ? nil : BaselineEntry(digest: nil, modified: now, flags: .localOnly)
                case .live:
                    if expired {
                        entries[key] = nil
                    } else {
                        entries[key] = BaselineEntry(digest: nil, modified: stamp)
                        siteChanged = true
                    }
                }
            }
            // Old tombstones go (another device that was away longer sends its copy again, which is right).
            for (key, entry) in entries where entry.isTombstone && now.timeIntervalSince(entry.modified) > options.tombstoneLifetime {
                entries[key] = nil
            }
            state.sites[site] = entries.isEmpty ? nil : entries
            if siteChanged { changed.insert(site) }
        }
        if !changed.isEmpty {
            log?("local changes: \(changed.sorted().joined(separator: ", "))")
            markDirty(changed)
        } else {
            persistSoon()
        }
        return jar
    }

    private func reject(_ site: String) {
        guard state.rejected[site] == nil else { return }
        log?("\(site) signed this device out right after another device's sign-in was applied: not synced here")
        state.rejected[site] = options.now()
        state.sites[site] = nil
        state.dirty.remove(site)
        trials[site] = nil
        persistSoon()
        onRejected?(site)
    }

    // MARK: Navigation

    /// Whether another device's sign-in is still being tried out on this device: until it has been in
    /// use for `rejectionWindow`, nothing of the site is sent from here.
    private func onTrial(_ site: String, now: Date) -> Bool {
        guard let trial = trials[site] else { return false }
        if trial.firstUse.map({ now.timeIntervalSince($0) < options.rejectionWindow }) ?? (now.timeIntervalSince(trial.at) < options.rejectionWatch) {
            return true
        }
        trials[site] = nil
        state.accepted.insert(site)
        return false
    }

    /// A page of `site` loaded (main frame, a user's tab): the trial of a sign-in that arrived runs from here.
    public func siteUsed(_ site: String) {
        guard var trial = trials[site], trial.firstUse == nil else { return }
        trial.firstUse = options.now()
        trials[site] = trial
        DispatchQueue.main.asyncAfter(deadline: .now() + options.rejectionWindow + 0.2) { [weak self] in
            MainActor.assumeIsolated { self?.scheduleObserve() }   // what changed meanwhile
        }
    }

    /// The user is signing in to `site`: until it is known how that ends (`userSignedIn`, `signInEnded`,
    /// at most 15 s), what other devices send for the site isn't applied, only kept.
    public func signInStarted(_ site: String) {
        guard isRunning else { return }
        signingIn[site] = options.now().addingTimeInterval(15)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15.2) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.signingIn[site].map({ $0 <= self.options.now() }) ?? false else { return }
                self.signInEnded(site)
            }
        }
    }

    public func signInEnded(_ site: String) {
        guard signingIn.removeValue(forKey: site) != nil, let kept = remoteCache[site] else { return }
        Task { await self.transport(self.transport, received: [kept]) }
    }

    private var signingIn: [String: Date] = [:]
    private var noticed: Date?
    private var applyingUntil = Date.distantPast

    /// The user signed in to `site` on this device: its session now outranks the other devices'.
    public func userSignedIn(_ site: String) {
        guard isRunning, isSynced(site: site) else { return }
        log?("the user signed in to \(site)")
        state.signedIn[site] = options.now()
        signingIn[site] = nil
        trials[site] = nil
        state.accepted.insert(site)
        markDirty([site])
        scheduleObserve()
    }

    /// A page of `site` shows its sign-in form: during a trial, the site refused the sign-in.
    public func siteAsksToSignIn(_ site: String) {
        if onTrial(site, now: options.now()), trials[site]?.firstUse != nil { reject(site) }
    }

    /// Whether another device's changes are being applied or fetched right now (a navigation to
    /// `site` should wait for them, `waitUntilSettled`).
    public func isSettling(site: String) -> Bool {
        receiving.contains(site) || (fetchStarted.map { options.now().timeIntervalSince($0) < 3 } ?? false)
    }

    /// Returns once nothing is being fetched or applied, or after `timeout` seconds.
    public func waitUntilSettled(timeout: TimeInterval) async {
        guard !receiving.isEmpty || fetchStarted != nil else { return }
        waiterSerial += 1
        let id = waiterSerial
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            idleWaiters.append((id, continuation))
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let index = self.idleWaiters.firstIndex(where: { $0.id == id }) else { return }
                    self.idleWaiters.remove(at: index).continuation.resume()
                }
            }
        }
    }

    private var waiterSerial = 0

    private func resumeIdleWaiters() {
        guard receiving.isEmpty, fetchStarted == nil else { return }
        let waiting = idleWaiters
        idleWaiters = []
        waiting.forEach { $0.continuation.resume() }
    }

    // MARK: Transport delegate

    public func transport(_ transport: LoginSyncTransport, payloadFor site: String) async -> SitePayload? {
        await locked { await self.payloadLocked(for: site) }
    }

    private var payloadGeneration: [String: Int] = [:]
    /// The jar as looked at for the send in progress; nil once any cookie changed or the send is over.
    private var sendJar: Jar?

    private func payloadLocked(for site: String) async -> SitePayload? {
        if site == Self.settingsSite {
            var entries: [String: SyncEntry] = remoteCache[site]?.entries ?? [:]
            for (key, entry) in state.sites[site] ?? [:] {
                let mine = SyncEntry(value: entry.isTombstone ? nil : Data("1".utf8), modified: entry.modified)
                if let theirs = entries[key], !mine.wins(over: theirs) { continue }
                entries[key] = mine
            }
            payloadGeneration[site] = generation
            return SitePayload(site: site, entries: entries)
        }
        guard isSynced(site: site) else { return nil }
        // One look for all sites of a send, unless a cookie changed since: what is sent is what was
        // recorded (the digests below), and a later change is sent by itself.
        let jar: Jar
        if let sendJar { jar = sendJar } else {
            jar = await observeCookiesLocked(mode: .live)
            sendJar = jar
        }
        let cookies = jar[site] ?? [:]
        guard isSynced(site: site) else { return nil }
        let base = state.sites[site] ?? [:]
        var mine: [String: SyncEntry] = [:]
        for (key, entry) in base {
            if entry.flags.contains(.localOnly) || entry.flags.contains(.phantom) { continue }
            if entry.isTombstone { mine[key] = SyncEntry(value: nil, modified: entry.modified); continue }
            switch SyncKey.kind(of: key) {
            case .cookie:
                // Only what was recorded: changes during a trial wait.
                if let item = cookies[key], entry.digest == item.digest {
                    mine[key] = SyncEntry(value: item.portable.data, modified: entry.modified)
                }
            case .localStorage:
                break
            case nil:
                break
            }
        }
        // Storage items, read from the page's last report or from the store.
        let origins = Set(base.keys.compactMap { SyncKey.storageParts($0)?.origin })
        for origin in origins {
            var items = storageCache[origin]
            if items == nil { items = await local.readStorage(origin: origin) }
            guard let items else { continue }
            for (name, value) in items {
                let key = SyncKey.localStorage(origin: origin, key: name)
                guard let entry = base[key], !entry.isTombstone, !entry.flags.contains(.phantom),
                      !entry.flags.contains(.localOnly),   // as for cookies above
                      entry.digest == SyncDigest.salted(Data(value.utf8), salt: state.salt) else { continue }
                mine[key] = SyncEntry(value: Data(value.utf8), modified: entry.modified)
            }
        }
        // Keep what the server has that this device doesn't (values it couldn't apply, trimmed items).
        // After a newer sign-in here, only this device's session counts.
        let signedIn = state.signedIn[site], cached = remoteCache[site]
        let newer = Self.isLater(signedIn, than: cached?.signedIn)
        var entries = newer ? [:] : cached?.entries ?? [:]
        for (key, entry) in mine {
            if let theirs = entries[key] {
                if !entry.wins(over: theirs) { continue }
                // This device's copy of that very version.
                if let base = base[key], theirs.modified >= entry.modified, let value = theirs.value, let cookie = PortableCookie.decode(value),
                   isRecorded(cookie.identityData, in: base) { continue }
            }
            entries[key] = entry
        }
        payloadGeneration[site] = generation
        if let cached, cached.entries == entries, !newer { return nil }   // nothing new
        guard !entries.isEmpty else { return nil }
        return SitePayload(site: site, entries: entries, signedIn: signedIn)
    }

    public func transport(_ transport: LoginSyncTransport, didSave payloads: [SitePayload]) {
        for payload in payloads {
            remoteCache[payload.site] = payload
            for key in payload.entries.keys { state.sites[payload.site]?[key]?.flags.remove(.fresh) }
            if (dirtyGeneration[payload.site] ?? 0) <= (payloadGeneration[payload.site] ?? 0) {
                state.dirty.remove(payload.site)
            }
            sentCount += 1
        }
        state.lastSync = options.now()
        persistSoon()
    }

    /// A site's record had nothing new to send (`payloadFor` returned nil).
    public func transport(_ transport: LoginSyncTransport, nothingToSendFor site: String) {
        if (dirtyGeneration[site] ?? 0) <= (payloadGeneration[site] ?? 0) { state.dirty.remove(site) }
        persistSoon()
    }

    public func transport(_ transport: LoginSyncTransport, received payloads: [SitePayload]) async {
        guard isRunning, !payloads.isEmpty else { return }
        let sites = Set(payloads.map(\.site))
        receiving.formUnion(sites)
        await locked { await self.receiveLocked(payloads) }
        receiving.subtract(sites)
        state.lastSync = options.now()
        persistSoon()
        resumeIdleWaiters()
    }

    private func receiveLocked(_ payloads: [SitePayload]) async {
        // This device's own changes first, with their real times.
        await observeCookiesLocked(mode: state.joined ? .live : .join)
        var jar = await jar()
        for payload in payloads {
            let site = payload.site.lowercased()
            if site == Self.settingsSite { receiveSettings(payload); continue }
            remoteCache[site] = mergedCache(remoteCache[site], payload)
            guard isSynced(site: site), signingIn[site].map({ $0 <= options.now() }) ?? true else { continue }
            await merge(remoteCache[site]!, site: site, jar: &jar)
        }
        persistSoon()
    }

    private func mergedCache(_ old: SitePayload?, _ new: SitePayload) -> SitePayload {
        guard var merged = old, !Self.isLater(new.signedIn, than: old?.signedIn) else { return new }
        if Self.isLater(merged.signedIn, than: new.signedIn) { return merged }
        for (key, entry) in new.entries {
            if let current = merged.entries[key], !entry.wins(over: current), current != entry { continue }
            merged.entries[key] = entry
        }
        return merged
    }

    private func isRecorded(_ identity: Data, in base: BaselineEntry) -> Bool {
        isRecorded(SyncDigest.salted(identity, salt: state.salt), in: base)
    }

    private func isRecorded(_ digest: String, in base: BaselineEntry) -> Bool {
        base.digest == digest || base.source == digest
    }

    static func isLater(_ a: Date?, than b: Date?) -> Bool {
        (a ?? epoch).timeIntervalSince(b ?? epoch) > 0.001   // dates lose nanoseconds on the way
    }

    private func receiveSettings(_ payload: SitePayload) {
        remoteCache[Self.settingsSite] = mergedCache(remoteCache[Self.settingsSite], payload)
        var entries = state.sites[Self.settingsSite] ?? [:]
        var needsSend = false
        for (key, remote) in payload.entries {
            let mine = entries[key].map { SyncEntry(value: $0.isTombstone ? nil : Data("1".utf8), modified: $0.modified) }
            if let mine, mine.value == remote.value { continue }
            if let mine, mine.wins(over: remote) { needsSend = true; continue }
            entries[key] = BaselineEntry(digest: remote.value == nil ? nil : "1", modified: remote.modified)
            if remote.value != nil, key.hasPrefix("x\u{1F}") { forget(site: String(key.dropFirst(2)), deleteRemote: false) }
        }
        for key in entries.keys where payload.entries[key] == nil { needsSend = true; _ = key }
        state.sites[Self.settingsSite] = entries
        if needsSend { markDirty([Self.settingsSite]) }
    }

    private func merge(_ remote: SitePayload, site: String,
                       jar: inout Jar) async {
        let now = options.now()
        var entries = state.sites[site] ?? [:]
        let cookies = jar[site] ?? [:]
        let hadCookies = entries.contains { SyncKey.kind(of: $0.key) == .cookie && !$0.value.isTombstone && !$0.value.flags.contains(.fresh) }
        // A later sign-in on another device replaces this device's session; an earlier one never does.
        let theirSession = Self.isLater(remote.signedIn, than: state.signedIn[site])
        let mySession = Self.isLater(state.signedIn[site], than: remote.signedIn)
        var setCookies: [(key: String, cookie: PortableCookie, modified: Date)] = []
        var deleteCookies: [(key: String, cookie: HTTPCookie, modified: Date)] = []
        var storageSet: [String: [String: (value: String, modified: Date)]] = [:]
        var storageRemove: [String: [String: Date]] = [:]
        var needsSend = false
        // Local storage values, only when a tie has to be broken on them.
        var storageValues: [String: [String: String]] = [:]
        func localStorageValue(_ origin: String, _ name: String) async -> String? {
            if storageValues[origin] == nil {
                if let cached = storageCache[origin] { storageValues[origin] = cached }
                else { storageValues[origin] = await local.readStorage(origin: origin) ?? [:] }
            }
            return storageValues[origin]?[name]
        }

        for (key, theirs) in remote.entries {
            guard let kind = SyncKey.kind(of: key) else { continue }
            let base = entries[key]
            if mySession { needsSend = true; continue }
            // What this device has for the key, as a synced entry.
            var mine: SyncEntry?
            var sameContent = false
            switch kind {
            case .cookie:
                if let item = cookies[key] {
                    // Changed since the look above (and not merely waiting for a trial to end): just now.
                    let recorded = onTrial(site, now: now) || base.map { isRecorded(item.digest, in: $0) } ?? !state.joined
                    mine = SyncEntry(value: item.portable.data, modified: recorded ? base?.modified ?? Self.epoch : options.now())
                    if !recorded { scheduleObserve() }
                    if let value = theirs.value, let other = PortableCookie.decode(value) {
                        // Exactly what was recorded: what the jar holds now is newer and not recorded yet.
                        if let base, !base.flags.contains(.localOnly), theirs.modified <= base.modified,
                           isRecorded(other.identityData, in: base) { continue }
                        sameContent = other.identityData == item.portable.identityData
                            && !Self.significantExpiryChange(other.expires, item.portable.expires)
                    }
                } else if let base, base.isTombstone {
                    mine = SyncEntry(value: nil, modified: base.modified)
                    sameContent = theirs.value == nil
                }
            case .localStorage:
                if let base, !base.isTombstone, !base.flags.contains(.phantom) {
                    if let value = theirs.value, base.digest == SyncDigest.salted(value, salt: state.salt) {
                        sameContent = true
                        mine = SyncEntry(value: value, modified: base.modified)
                    } else if theirs.modified == base.modified, let parts = SyncKey.storageParts(key) {
                        mine = SyncEntry(value: (await localStorageValue(parts.origin, parts.key)).map { Data($0.utf8) }, modified: base.modified)
                    } else {
                        mine = SyncEntry(value: Data(), modified: base.modified)   // the value only matters on ties
                    }
                } else if let base, base.isTombstone {
                    mine = SyncEntry(value: nil, modified: base.modified)
                    sameContent = theirs.value == nil
                }
            }
            if let mine {
                if sameContent {
                    if theirs.modified > mine.modified { entries[key]?.modified = theirs.modified }
                    entries[key]?.flags.remove(.fresh)
                    continue
                }
                let cleared = base.map { $0.isTombstone && $0.flags.contains(.localOnly) } ?? false
                let visitor = theirs.value != nil && (base?.flags.contains(.fresh) ?? false)
                guard theirs.wins(over: mine) || (!cleared && (theirSession || visitor)) else {
                    if !(base?.flags.contains(.localOnly) ?? false) { needsSend = true }
                    continue
                }
            } else if let base, base.flags.contains(.phantom), theirs.modified <= base.modified {
                continue   // the same value this store refused before
            }
            // Theirs is newer: apply it.
            switch kind {
            case .cookie:
                if let value = theirs.value {
                    guard let cookie = PortableCookie.decode(value), !cookie.isExpired(at: now),
                          options.siteOf(cookie.host) == site else {
                        entries[key] = nil
                        continue
                    }
                    setCookies.append((key, cookie, theirs.modified))
                } else if let item = cookies[key] {
                    deleteCookies.append((key, item.cookie, theirs.modified))
                } else {
                    entries[key] = BaselineEntry(digest: nil, modified: theirs.modified)
                }
            case .localStorage:
                guard let parts = SyncKey.storageParts(key), siteOfOrigin(parts.origin) == site else { continue }
                if let value = theirs.value, let text = String(data: value, encoding: .utf8) {
                    storageSet[parts.origin, default: [:]][parts.key] = (text, theirs.modified)
                } else {
                    storageRemove[parts.origin, default: [:]][parts.key] = theirs.modified
                }
            }
        }
        // Entries only this device has go to the server.
        for (key, entry) in entries where remote.entries[key] == nil && !entry.flags.contains(.localOnly) && !entry.flags.contains(.phantom) {
            if theirSession {
                // A leftover of the session that was replaced: stays here, never sent.
                entries[key]?.flags.insert(.localOnly)
                continue
            }
            let present = SyncKey.kind(of: key) == .cookie ? (entry.isTombstone || cookies[key] != nil) : true
            if present { needsSend = true; break }
        }

        let changesSomething = !setCookies.isEmpty || !deleteCookies.isEmpty || !storageSet.isEmpty || !storageRemove.isEmpty
        if changesSomething {
            applyingUntil = .distantFuture
            defer {
                applyingUntil = options.now().addingTimeInterval(0.2)
                sendJar = nil
            }
            await local.setCookies(setCookies.compactMap { $0.cookie.httpCookie })
            await local.deleteCookies(deleteCookies.map(\.cookie))
            for (origin, items) in storageSet {
                let removals = storageRemove.removeValue(forKey: origin) ?? [:]
                let ok = await local.writeStorage(origin: origin, set: items.mapValues(\.value), remove: Array(removals.keys))
                for (name, item) in items {
                    let key = SyncKey.localStorage(origin: origin, key: name)
                    entries[key] = BaselineEntry(digest: SyncDigest.salted(Data(item.value.utf8), salt: state.salt),
                                                 modified: item.modified, flags: ok ? [] : .phantom)
                }
                for (name, modified) in removals where ok {
                    entries[SyncKey.localStorage(origin: origin, key: name)] = BaselineEntry(digest: nil, modified: modified)
                }
                if ok, var cached = storageCache[origin] {
                    for (name, item) in items { cached[name] = item.value }
                    for name in removals.keys { cached[name] = nil }
                    storageCache[origin] = cached
                }
            }
            for (origin, removals) in storageRemove {
                let ok = await local.writeStorage(origin: origin, set: [:], remove: Array(removals.keys))
                for (name, modified) in removals where ok {
                    entries[SyncKey.localStorage(origin: origin, key: name)] = BaselineEntry(digest: nil, modified: modified)
                    storageCache[origin]?[name] = nil
                }
            }
            // What the store really holds now is what was seen: applying never reads as a change here.
            jar = await self.jar()
            let after = jar[site] ?? [:]
            for item in setCookies {
                if let held = after[item.key] {
                    entries[item.key] = BaselineEntry(digest: held.digest,
                                                      modified: item.modified, expires: held.portable.expires,
                                                      source: SyncDigest.salted(item.cookie.identityData, salt: state.salt))
                } else {
                    entries[item.key] = BaselineEntry(digest: SyncDigest.salted(item.cookie.identityData, salt: state.salt),
                                                      modified: item.modified, expires: item.cookie.expires, flags: .phantom)
                }
            }
            for item in deleteCookies {
                entries[item.key] = BaselineEntry(digest: nil, modified: item.modified)
            }
            // Cookies of the same site that changed meanwhile (the apply itself made no changes of its own).
            for (key, held) in after where entries[key] == nil {
                entries[key] = BaselineEntry(digest: held.digest,
                                             modified: now, expires: held.portable.expires)
                needsSend = true
            }
            let session = Set(setCookies.filter { $0.cookie.httpOnly && after[$0.key] != nil }.map(\.key))
            if !session.isEmpty, theirSession || !hadCookies, !state.accepted.contains(site) || theirSession {
                state.accepted.remove(site)
                trials[site] = (now, session, nil)
            }
            appliedCount += setCookies.count + deleteCookies.count + storageSet.values.reduce(0) { $0 + $1.count }
            log?("applied \(setCookies.count) cookies, removed \(deleteCookies.count), \(storageSet.values.reduce(0) { $0 + $1.count }) storage items for \(site)")
        }
        if theirSession { state.signedIn[site] = remote.signedIn }
        state.sites[site] = entries.isEmpty ? nil : entries
        if needsSend { markDirty([site]) }
        // Only signal a newly arrived sign-in when the site had no cookies before or another device
        // sent a newer sign-in session — never for routine cookie refreshes on an already-signed-in site.
        if changesSomething { onApplied?(site, (!setCookies.isEmpty || !storageSet.isEmpty) && (!hadCookies || theirSession)) }
    }

    public func transportRemoteDataWasDeleted(_ transport: LoginSyncTransport) {
        log?("the synced data was removed from the server: sync stops on this device")
        resetAfterRemoval()
        state.removedRemotely = true
        persistNow()
        if isRunning {
            isRunning = false
            local.onCookiesChanged = nil
            observeTask?.cancel()
            sendTask?.cancel()
            transport.stop()
        }
        setStatus(.removedRemotely)
        onRemoteRemoved?()
    }

    public func transportNeedsFullResend(_ transport: LoginSyncTransport) {
        remoteCache = [:]
        let sites = Set(state.sites.keys)
        log?("the server's encrypted data was reset: sending \(sites.count) sites again")
        markDirty(sites)
    }

    public func transportStartsOver(_ transport: LoginSyncTransport) {
        state = SyncStateFile(salt: state.salt)
        remoteCache = [:]
        storageCache = [:]
        trials = [:]
        persistSoon()
    }

    public func transport(_ transport: LoginSyncTransport, statusChanged status: LoginSyncStatus) {
        sendJar = nil
        guard isRunning else { return }   // a stopped engine's late news (Off, removed) stays
        if case .synced(let date) = status { state.lastSync = date; persistSoon() }
        setStatus(status)
    }

    private func resetAfterRemoval() {
        let salt = state.salt
        state = SyncStateFile(salt: salt)
        remoteCache = [:]
        storageCache = [:]
        trials = [:]
        transport.reset()
    }

    private func setStatus(_ new: LoginSyncStatus) {
        guard new != status else { return }
        status = new
        onStatusChange?(new)
    }

    // MARK: Helpers

    func siteOfOrigin(_ origin: String) -> String {
        options.siteOf(URL(string: origin)?.host?.lowercased() ?? "")
    }

    /// "https://Example.com:443/" → "https://example.com"; nil for anything but http(s).
    public static func normalizedOrigin(_ text: String) -> String? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        if let port = url.port, port != defaultPort { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }

    /// One operation at a time (observing, merging, building payloads all await WebKit).
    private func locked<T>(_ body: () async -> T) async -> T {
        if busy { await withCheckedContinuation { waiters.append($0) } }
        busy = true
        defer {
            if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
        }
        return await body()
    }

    private func persistSoon() {
        guard saveTask == nil else { return }
        let task = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                _ = self?.persist()
            }
        }
        saveTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: task)
    }

    /// Hands the state over to be written in the background (only what changed is).
    private func persist() -> @Sendable () -> Bool {
        saveTask?.cancel()
        saveTask = nil
        return stateFile.save(state)
    }

    /// Returns once the state is on the disk (sync stops, the app quits).
    public func persistNow() {
        _ = persist()
        stateFile.flush()
    }

    public func transportWillSaveState(_ transport: LoginSyncTransport) -> @Sendable () -> Bool { persist() }

    /// Sync stays on, but the app may end now: everything pending is on the disk when this returns.
    public func flushToDisk() {
        persistNow()
        transport.flushToDisk()
    }

    /// Forgets everything this device recorded (turning sync off for good on this profile).
    public func eraseLocalState() {
        stop()
        let salt = state.salt
        state = SyncStateFile(salt: salt)
        remoteCache = [:]
        storageCache = [:]
        transport.reset()
        stateFile.remove()
    }

    #if DEBUG
    /// Tests: the recorded state of a site (key → (is tombstone, modified)), no digests.
    public func debugEntries(_ site: String) -> [String: (deleted: Bool, modified: Date, flags: UInt8)] {
        (state.sites[site] ?? [:]).mapValues { ($0.isTombstone, $0.modified, $0.flags.rawValue) }
    }
    public var debugDirty: Set<String> { state.dirty }
    #endif
}
