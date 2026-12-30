import Foundation

/// The device's saved passwords, as the password sync engine sees them. The Mac's and the
/// iPhone's password stores implement it; tests use one in memory.
@MainActor
public protocol PasswordSyncLocalStore: AnyObject {
    /// The saved logins, without passwords; nil when the store couldn't be read.
    func savedLogins() async -> [SavedLogin]?
    /// The passwords of these logins (by key), read without asking the user. A login whose
    /// password needs the user first (Touch ID on the Mac) is left out.
    func passwords(for logins: [SavedLogin]) async -> [String: String]
    /// Writes other devices' changes, never asking the user. Returns the keys of the logins
    /// that were written or deleted; the rest are tried again later.
    func apply(saving: [PortableLogin], deleting: [SavedLogin]) async -> Set<String>
    /// The "never save" sites (origins).
    var neverSaveOrigins: [String] { get }
    func setNeverSave(_ origin: String, _ never: Bool)
}

/// Keeps saved passwords and the "never save" sites the same on every device of the same iCloud
/// account (docs/login-sync.md, Passwords). Same transport as login sync, a zone of its own.
///
/// How it stays correct:
/// * Each login (origin + username, `PasswordSyncKey`) is an entry with the time its password last
///   changed; the later change wins, decided the same way on every device.
/// * A deletion is a tombstone with its time, so a deleted login doesn't come back from a device
///   that still has an older copy. Deletions are only ever sent for an explicit delete on this
///   device (`localDeleted`): a login that is merely missing (a store that couldn't be read, a
///   device that never had it) is never sent as a deletion, so a first sync adds what either
///   side lacks. Deletions other devices already sent still apply to older copies here.
/// * What the store holds is compared with what this device last recorded (digests and times
///   only): only real changes are sent. Values another device sent are recorded once written, so
///   writing them never looks like a change here (no sync loops).
/// * Passwords are read only when they must be sent and weren't handed over when they changed. On
///   the Mac that read needs Touch ID: what can't be read waits (`waitingCount`) until the user
///   allows it, and is never sent half-known.
/// * A change that couldn't be written here is fetched again later, also after a relaunch
///   (`unapplied`, on disk). A record is only ever replaced with everything this device has seen
///   of it, also when two devices made one for the same bucket. Other devices' passwords are kept
///   in memory only from a fetch until the record is merged or sent.
@MainActor
public final class PasswordSyncEngine: LoginSyncTransportDelegate {
    public struct Options {
        public var now: () -> Date = Date.init
        /// Changes go out this long after the last one (several saves become one send).
        public var sendDelay: TimeInterval = 2
        /// Tombstones are kept this long, then dropped from the records.
        public var tombstoneLifetime: TimeInterval = 365 * 86_400
        public init() {}
    }

    static let epoch = Date(timeIntervalSince1970: 0)
    /// Dates lose sub-millisecond precision on the way.
    static let tolerance: TimeInterval = 0.001
    /// The keychain stamps an item a moment before Kite records it.
    static let stampSlack: TimeInterval = 2

    public let transport: LoginSyncTransport
    public let local: PasswordSyncLocalStore
    public var options: Options
    private let stateStore: StateFile<PasswordSyncStateFile>
    private var state: PasswordSyncStateFile
    /// The digests' key, and the one before it while records made with it remain.
    private var salt: Data
    private var previousSalt: Data?
    private let saltStore: PasswordSyncSaltStore?
    private let saltName: String
    /// No salt store, or it refused the salt: the salt stays in the state file (tests).
    private var saltInFile: Bool

    public private(set) var status: LoginSyncStatus = .off
    public private(set) var isRunning = false
    public var onStatusChange: ((LoginSyncStatus) -> Void)?
    /// Another device's changes were written here (count of logins and sites).
    public var onApplied: ((Int) -> Void)?
    /// The synced data was removed from the server: sync stopped here.
    public var onRemoteRemoved: (() -> Void)?
    /// Diagnostics: counts only, never sites, usernames or passwords.
    public var log: ((String) -> Void)?

    /// Logins changed on this device whose password couldn't be read without the user.
    public private(set) var waitingCount = 0
    /// Statistics for tests and diagnostics.
    public private(set) var sentCount = 0
    public private(set) var appliedCount = 0

    /// Whether this device's changes are recorded: not after sync was turned off or removed
    /// (`eraseLocalState`, a removal) until it starts again, so nothing recorded meanwhile is
    /// sent once it is back on (turning it on again is a first sync).
    private var recording = true
    /// key digest → key, for keys this run has seen (never on disk).
    private var keys: [String: String] = [:]
    /// This device's changes not on the server yet, with their values (memory only).
    private var outgoing: [String: SyncEntry] = [:]
    /// What this device has of a bucket's server record(s), merged (memory only). Dropped once
    /// nothing of it waits to be sent: the transport fetches the record again before a send.
    private var remoteCache: [String: SitePayload] = [:]
    /// Fingerprint of a bucket's record as last fetched or saved (no values).
    private var serverPrint: [String: String] = [:]
    /// Writes of other devices' values in progress: the store's change hooks for them are no news.
    private var applyingSaves: [String: String] = [:]   // key → value digest
    private var applyingDeletes: Set<String> = []
    private var sendTask: DispatchWorkItem?
    private var saveTask: DispatchWorkItem?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// `saltStore`: where the digests' key is kept (the keychain in the apps). nil keeps it in the
    /// state file (tests).
    public init(transport: LoginSyncTransport, local: PasswordSyncLocalStore, stateURL: URL?,
                saltStore: PasswordSyncSaltStore? = nil, options: Options = Options()) {
        self.transport = transport
        self.local = local
        self.options = options
        self.saltStore = saltStore
        stateStore = SyncStatePreload.file(stateURL, excludedFromBackup: true)
        saltName = stateURL?.deletingPathExtension().lastPathComponent ?? "Passwords"
        let loaded = stateStore.load().flatMap { $0.salt.map { $0.count < 16 } ?? false ? nil : $0 }
        (state, salt, previousSalt, saltInFile) = Self.open(loaded, saltStore: saltStore, name: saltName)
        transport.delegate = self
        if state.removedRemotely { status = .removedRemotely }
        if loaded != nil, loaded?.salt != nil, !saltInFile { persistNow() }   // the salt leaves the file at once
    }

    private static func currentName(_ name: String) -> String { name + ".key" }
    private static func previousName(_ name: String) -> String { name + ".previous-key" }

    /// The state and its key: a file from before the key moved to the keychain gets a new key, and
    /// its records are moved over to it one by one as their logins are seen (nothing is re-sent
    /// for it: a record moves only when the login or the password is known to be the same).
    private static func open(_ file: PasswordSyncStateFile?, saltStore: PasswordSyncSaltStore?, name: String)
        -> (PasswordSyncStateFile, Data, Data?, Bool) {
        guard let saltStore else {
            var state = file ?? PasswordSyncStateFile()
            let salt = state.salt ?? PasswordSyncStateFile.newSalt()
            state.salt = salt
            return (state, salt, nil, true)
        }
        if var state = file, let legacy = state.salt {
            let salt = PasswordSyncStateFile.newSalt()
            guard saltStore.setSalt(legacy, named: previousName(name)), saltStore.setSalt(salt, named: currentName(name)) else {
                return (state, legacy, nil, true)   // no keychain here: as before
            }
            for d in state.entries.keys { state.entries[d]?.legacy = 2 }
            state.salt = nil
            return (state, salt, legacy, false)
        }
        if var state = file {
            if let salt = saltStore.salt(named: currentName(name)) {
                let previous = state.entries.values.contains { $0.legacy != nil } ? saltStore.salt(named: previousName(name)) : nil
                if previous == nil { for d in state.entries.keys { state.entries[d]?.legacy = nil } }
                return (state, salt, previous, false)
            }
            // The key is gone (a restored backup, a reset keychain): nothing the file records can
            // be matched any more. Start over like a first sync.
            let removed = state.removedRemotely
            state = PasswordSyncStateFile()
            state.removedRemotely = removed
            let salt = PasswordSyncStateFile.newSalt()
            if saltStore.setSalt(salt, named: currentName(name)) { return (state, salt, nil, false) }
            state.salt = salt
            return (state, salt, nil, true)
        }
        let salt = saltStore.salt(named: currentName(name)) ?? PasswordSyncStateFile.newSalt()
        if saltStore.salt(named: currentName(name)) == salt || saltStore.setSalt(salt, named: currentName(name)) {
            return (PasswordSyncStateFile(), salt, nil, false)
        }
        return (PasswordSyncStateFile(salt: salt), salt, nil, true)
    }

    // MARK: Lifecycle

    public var lastSync: Date? { state.lastSync }
    public var wasRemovedRemotely: Bool { state.removedRemotely }
    public var hasJoined: Bool { state.joined }
    /// Changes recorded here that aren't on the server yet.
    public var hasChangesToSend: Bool { !state.dirty.isEmpty }

    /// Starts syncing: records what the store holds (with the store's own change times, so a first
    /// sync merges both sides by time), fetches, then sends what is new. Nothing is sent before a
    /// first fetch got through: a record this device doesn't know yet would be made a second time.
    public func start() async {
        guard !isRunning else { return }
        isRunning = true
        recording = true
        state.removedRemotely = false
        setStatus(.starting)
        await transport.start()
        guard isRunning else { return }
        await scan()
        let fetched = await transport.fetchChanges()
        guard isRunning else { return }
        await retryUnapplied()
        guard isRunning else { return }
        if fetched {
            await join()
        } else {
            log?("the first fetch didn't get through: nothing is sent until one does")
            persistSoon()
        }
        log?("started; \(state.entries.count) logins known, \(state.dirty.count) records to send, \(waitingCount) waiting")
    }

    private func join() async {
        if !state.joined {
            state.joined = true
            persistSoon()
        }
        if !state.dirty.isEmpty {
            transport.markChanged(state.dirty)
            await transport.sendChanges()
        }
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        sendTask?.cancel()
        transport.stop()
        persistNow()
        setStatus(.off)
    }

    /// Fetches other devices' changes now (launch, activation, push), and what couldn't be
    /// written here before.
    public func fetch() async {
        guard isRunning else { return }
        let fetched = await transport.fetchChanges()
        guard isRunning else { return }
        await retryUnapplied()
        if fetched, !state.joined, isRunning { await join() }
    }

    /// Records with changes that couldn't be written here: fetched again and merged.
    private func retryUnapplied() async {
        guard !state.unapplied.isEmpty else { return }
        let buckets = state.unapplied
        state.unapplied = []
        // Failures while merging put their buckets back; a record that couldn't be read keeps them all.
        if !(await transport.refetch(sites: buckets)) { state.unapplied.formUnion(buckets) }
        persistSoon()
    }

    /// Sends pending changes now.
    public func flush() async {
        sendTask?.cancel()
        guard isRunning else { return }
        if !state.dirty.isEmpty { transport.markChanged(state.dirty) }
        await transport.sendChanges()
    }

    /// Deletes everything synced from the server and stops syncing on this device. Nothing is
    /// removed from the store.
    public func removeRemoteData() async throws {
        try await transport.deleteAll()
        stop()
        resetState()
        state.removedRemotely = false
        persistNow()
        setStatus(.off)
    }

    /// Forgets everything this device recorded (sync turned off): turning it on again is a first
    /// sync, which adds what either side lacks and sends no deletion made here meanwhile.
    public func eraseLocalState() {
        stop()
        resetState()
        stateStore.remove()
    }

    private func resetState() {
        state = PasswordSyncStateFile(salt: saltInFile ? salt : nil)
        dropPreviousSalt()
        keys = [:]
        outgoing = [:]
        remoteCache = [:]
        serverPrint = [:]
        waitingCount = 0
        recording = false
        transport.reset()
    }

    // MARK: Digests

    private func digest(forKey key: String) -> String {
        let d = PasswordSyncStateFile.keyDigest(key, salt: salt)
        keys[d] = key
        if state.entries[d] == nil, let previousSalt {
            let old = PasswordSyncStateFile.keyDigest(key, salt: previousSalt)
            if var base = state.entries[old], base.legacy == 2 {
                state.entries[old] = nil
                base.legacy = base.digest == nil || base.digest == "1" ? nil : 1
                state.entries[d] = base
            }
        }
        return d
    }

    private func valueDigest(_ password: String) -> String { PasswordSyncStateFile.valueDigest(password, salt: salt) }

    /// Whether this device recorded this password for the entry; a digest made with the previous
    /// key that matches is moved over.
    private func recorded(_ d: String, is password: String) -> Bool {
        guard let base = state.entries[d], let digest = base.digest else { return false }
        let current = valueDigest(password)
        if digest == current { return true }
        guard base.legacy != nil, let previousSalt, digest == PasswordSyncStateFile.valueDigest(password, salt: previousSalt) else { return false }
        state.entries[d]?.digest = current
        state.entries[d]?.legacy = nil
        return true
    }

    /// Whether the entry is what this device recorded (same content; times aren't compared).
    private func sameValue(_ d: String, _ entry: SyncEntry) -> Bool {
        guard let base = state.entries[d] else { return false }
        guard let value = entry.value else { return base.digest == nil }
        if let login = PortableLogin.decode(value) { return recorded(d, is: login.password) }
        return base.digest == "1"
    }

    private func digest(of entry: SyncEntry) -> String? {
        guard let value = entry.value else { return nil }
        if let login = PortableLogin.decode(value) { return valueDigest(login.password) }
        return "1"
    }

    private func dropPreviousSalt() {
        guard previousSalt != nil, !state.entries.values.contains(where: { $0.legacy != nil }) else { return }
        previousSalt = nil
        saltStore?.setSalt(nil, named: Self.previousName(saltName))
    }

    private static func fingerprint(_ entries: [String: SyncEntry]) -> String { SyncDigest.plain(SyncCodec.stable(entries)) }

    // MARK: Changes on this device

    /// The store saved these logins (a new login, a new password, an import), with the passwords
    /// it was handed: they go out from memory, nothing is read back. A password too long to sync
    /// stays on this device.
    public func localSaved(_ logins: [(login: SavedLogin, password: String)]) {
        guard recording else { return }
        let now = options.now()
        var changed: Set<String> = []
        for (login, password) in logins where !password.isEmpty {
            let key = login.key
            guard PasswordSyncKey.isSyncable(key: key, password: password) else { continue }
            let d = digest(forKey: key), digest = valueDigest(password)
            if applyingSaves[key] == digest { continue }   // another device's value being written
            if recorded(d, is: password) {
                state.entries[d]?.seen = now
                continue
            }
            // Later than whatever this device knew, whatever the clocks say: the user just did it.
            let modified = max(now, (state.entries[d]?.modified ?? Self.epoch).addingTimeInterval(Self.tolerance * 2))
            let bucket = PasswordSyncKey.bucket(for: key)
            state.entries[d] = PasswordBaseline(digest: digest, modified: modified, seen: now, bucket: bucket, pending: true)
            outgoing[key] = SyncEntry(value: PortableLogin(origin: login.origin, username: login.username, password: password,
                                                           created: login.created ?? now).data, modified: modified)
            changed.insert(bucket)
        }
        markDirty(changed)
    }

    /// The user deleted these logins here: the deletion reaches the other devices.
    public func localDeleted(_ logins: [SavedLogin]) {
        guard recording else { return }
        let now = options.now()
        var changed: Set<String> = []
        for login in logins {
            let key = login.key, d = digest(forKey: key)
            if applyingDeletes.contains(key) { continue }
            if let base = state.entries[d], base.isTombstone { continue }
            let modified = max(now, (state.entries[d]?.modified ?? Self.epoch).addingTimeInterval(Self.tolerance * 2))
            let bucket = PasswordSyncKey.bucket(for: key)
            state.entries[d] = PasswordBaseline(digest: nil, modified: modified, seen: now, bucket: bucket, pending: true)
            outgoing[key] = SyncEntry(value: nil, modified: modified)
            changed.insert(bucket)
        }
        markDirty(changed)
    }

    /// A site was added to (or removed from) the "never save" list here.
    public func localNeverSave(_ origin: String, _ never: Bool) {
        guard recording else { return }
        let key = PasswordSyncKey.never(origin: origin), d = digest(forKey: key)
        let base = state.entries[d]
        if base.map({ $0.isTombstone != never }) ?? !never { return }   // already recorded so
        let now = options.now()
        let modified = max(now, (base?.modified ?? Self.epoch).addingTimeInterval(Self.tolerance * 2))
        state.entries[d] = PasswordBaseline(digest: never ? "1" : nil, modified: modified, seen: now,
                                            bucket: PasswordSyncKey.neverBucket, pending: true)
        outgoing[key] = SyncEntry(value: never ? Data("1".utf8) : nil, modified: modified)
        markDirty([PasswordSyncKey.neverBucket])
    }

    /// Compares the store with what this device recorded and records what changed (logins added
    /// or changed while nobody told the engine: an import of another kind, a copy of older items,
    /// a change made while Kite wasn't syncing). Reads only those passwords; what can't be read
    /// without the user is counted in `waitingCount`.
    public func scan() async {
        await locked { await self.scanLocked() }
    }

    private func scanLocked() async {
        guard let list = await local.savedLogins() else { return }
        let now = options.now()
        var candidates: [SavedLogin] = [], present: Set<String> = []
        for login in list {
            let key = login.key, d = digest(forKey: key)
            present.insert(d)
            guard let base = state.entries[d] else { candidates.append(login); continue }
            if base.isTombstone || (base.pending && outgoing[key] == nil) { candidates.append(login); continue }
            if let modified = login.modified, modified.timeIntervalSince(base.seen ?? Self.epoch) > Self.stampSlack {
                candidates.append(login)
            }
        }
        let values = candidates.isEmpty ? [:] : await local.passwords(for: candidates)
        var waiting = 0, changed: Set<String> = [], deletions: [SavedLogin] = []
        for login in candidates {
            let key = login.key, d = digest(forKey: key), bucket = PasswordSyncKey.bucket(for: key)
            let base = state.entries[d]
            // A deletion from another device that is newer than this copy wasn't written yet.
            if let base, base.isTombstone, !base.pending, (login.modified ?? Self.epoch) <= base.modified.addingTimeInterval(Self.stampSlack) {
                deletions.append(login)
                continue
            }
            guard let password = values[key], !password.isEmpty else { waiting += 1; continue }
            guard PasswordSyncKey.isSyncable(key: key, password: password) else { continue }   // stays on this device
            if base != nil, recorded(d, is: password), let base = state.entries[d] {
                state.entries[d]?.seen = now
                if base.pending {
                    outgoing[key] = SyncEntry(value: PortableLogin(origin: login.origin, username: login.username, password: password,
                                                                   created: login.created).data, modified: base.modified)
                    changed.insert(bucket)
                }
                continue
            }
            // Changed here: the store's own time says when (a first sync merges both sides by it).
            var modified = login.modified ?? (state.joined ? now : Self.epoch)
            if state.joined, let base { modified = max(modified, base.modified.addingTimeInterval(Self.tolerance * 2)) }
            state.entries[d] = PasswordBaseline(digest: valueDigest(password), modified: modified, seen: now, bucket: bucket, pending: true)
            outgoing[key] = SyncEntry(value: PortableLogin(origin: login.origin, username: login.username, password: password,
                                                           created: login.created).data, modified: modified)
            changed.insert(bucket)
        }
        // "Never save" sites: added here without the engine noticing.
        for origin in local.neverSaveOrigins {
            let key = PasswordSyncKey.never(origin: origin), d = digest(forKey: key)
            present.insert(d)
            if let base = state.entries[d], !base.isTombstone { continue }
            let modified = state.joined ? max(now, (state.entries[d]?.modified ?? Self.epoch).addingTimeInterval(Self.tolerance * 2)) : Self.epoch
            state.entries[d] = PasswordBaseline(digest: "1", modified: modified, seen: now, bucket: PasswordSyncKey.neverBucket, pending: true)
            outgoing[key] = SyncEntry(value: Data("1".utf8), modified: modified)
            changed.insert(PasswordSyncKey.neverBucket)
        }
        if !deletions.isEmpty {
            let done = await apply(saving: [], deleting: deletions)
            if done < deletions.count { log?("\(deletions.count - done) deletions not written here yet") }
        }
        // Tombstones the records dropped (older than their lifetime) whose login this device
        // doesn't have: nothing left to delete here, nothing to send.
        let cutoff = now.addingTimeInterval(-options.tombstoneLifetime)
        for (d, base) in state.entries where base.isTombstone && !base.pending && base.modified < cutoff && !present.contains(d) {
            state.entries[d] = nil
            keys[d] = nil
        }
        dropPreviousSalt()
        waitingCount = waiting
        markDirty(changed)
        persistSoon()
    }

    // MARK: Transport delegate

    public func transport(_ transport: LoginSyncTransport, payloadFor site: String) async -> SitePayload? {
        await locked { await self.payloadLocked(for: site) }
    }

    private func payloadLocked(for bucket: String) async -> SitePayload? {
        // Before a first fetch got through, records this device doesn't know yet would be made again.
        guard state.joined else { return nil }
        let cached = remoteCache[bucket]
        var entries = cached?.entries ?? [:]
        // Keys of what the server holds, for pending deletions recorded before a relaunch.
        var serverKeys: [String: String] = [:]
        for key in entries.keys { serverKeys[digest(forKey: key)] = key }
        let pending = state.entries.filter { $0.value.bucket == bucket && $0.value.pending }
        // Nothing of this device's own, but the record(s) seen here hold more than the server's
        // copy (two records for the bucket were merged): the merged record is sent.
        let merged = cached.map { Self.fingerprint($0.entries) != serverPrint[bucket] } ?? false
        guard !pending.isEmpty || merged else { return nil }
        var unread: [(digest: String, login: SavedLogin)] = []
        for (d, base) in pending {
            guard let key = keys[d] ?? serverKeys[d] else {
                // A deletion of something the server never had, or a login gone from this device
                // since (its value can't be read any more): nothing to send.
                state.entries[d]?.pending = false
                continue
            }
            let entry: SyncEntry
            if let out = outgoing[key], abs(out.modified.timeIntervalSince(base.modified)) <= Self.tolerance {
                entry = out
            } else if base.isTombstone {
                entry = SyncEntry(value: nil, modified: base.modified)
            } else if case .never? = PasswordSyncKey.parse(key) {
                entry = SyncEntry(value: Data("1".utf8), modified: base.modified)
            } else if case .login(let origin, let username)? = PasswordSyncKey.parse(key) {
                unread.append((d, SavedLogin(origin: origin, username: username)))
                continue
            } else { continue }
            if let theirs = entries[key], !entry.wins(over: theirs) { continue }
            entries[key] = entry
        }
        if !unread.isEmpty {
            // Pending since before a relaunch: read now if the store can without the user.
            let values = await local.passwords(for: unread.map(\.login))
            for (d, login) in unread {
                guard let base = state.entries[d], let password = values[login.key], recorded(d, is: password) else { continue }
                let entry = SyncEntry(value: PortableLogin(origin: login.origin, username: login.username, password: password).data,
                                      modified: base.modified)
                if let theirs = entries[login.key], !entry.wins(over: theirs) { continue }
                entries[login.key] = entry
            }
        }
        let cutoff = options.now().addingTimeInterval(-options.tombstoneLifetime)
        entries = entries.filter { $0.value.value != nil || $0.value.modified > cutoff }
        if Self.fingerprint(entries) == serverPrint[bucket] { return nil }   // nothing new
        guard !entries.isEmpty else { return nil }
        return SitePayload(site: bucket, entries: entries)
    }

    public func transport(_ transport: LoginSyncTransport, didSave payloads: [SitePayload]) {
        for payload in payloads {
            remoteCache[payload.site] = payload
            serverPrint[payload.site] = Self.fingerprint(payload.entries)
            settle(payload)
            sentCount += 1
        }
        state.lastSync = options.now()
        dropValues(Set(payloads.map(\.site)))
        persistSoon()
    }

    public func transport(_ transport: LoginSyncTransport, nothingToSendFor site: String) {
        if let cached = remoteCache[site] { settle(cached) }
        dropValues([site])
        persistSoon()
    }

    /// Forgets the passwords of these buckets' records once nothing of them waits to be sent; the
    /// transport fetches a record again before it is next sent.
    private func dropValues(_ buckets: Set<String>) {
        var dropped: Set<String> = []
        for bucket in buckets {
            guard let cached = remoteCache[bucket] else { continue }
            if state.dirty.contains(bucket) || Self.fingerprint(cached.entries) != serverPrint[bucket]
                || state.entries.values.contains(where: { $0.bucket == bucket && $0.pending }) { continue }
            remoteCache[bucket] = nil
            dropped.insert(bucket)
        }
        if !dropped.isEmpty { transport.invalidate(sites: dropped) }
    }

    /// Clears `pending` for what the server now holds, and the bucket's dirty mark once nothing waits.
    private func settle(_ payload: SitePayload) {
        for (key, entry) in payload.entries {
            let d = digest(forKey: key)
            guard let base = state.entries[d], base.pending, matches(entry, d) else { continue }
            state.entries[d]?.pending = false
            if outgoing[key].map({ abs($0.modified.timeIntervalSince(entry.modified)) <= Self.tolerance }) ?? false { outgoing[key] = nil }
        }
        // A pending deletion the server never had needs no send.
        for (d, base) in state.entries where base.bucket == payload.site && base.pending && base.isTombstone {
            if let key = keys[d], payload.entries[key] == nil { state.entries[d]?.pending = false }
        }
        if !state.entries.values.contains(where: { $0.bucket == payload.site && $0.pending }) { state.dirty.remove(payload.site) }
    }

    /// The server's entry is this device's recorded version (same time, same content).
    private func matches(_ entry: SyncEntry, _ d: String) -> Bool {
        guard let base = state.entries[d], abs(entry.modified.timeIntervalSince(base.modified)) <= Self.tolerance else { return false }
        return sameValue(d, entry)
    }

    public func transport(_ transport: LoginSyncTransport, received payloads: [SitePayload]) async {
        guard isRunning, !payloads.isEmpty else { return }
        await locked { await self.mergeLocked(payloads) }
        state.lastSync = options.now()
        persistSoon()
    }

    private func mergeLocked(_ payloads: [SitePayload]) async {
        var saves: [(key: String, login: PortableLogin, base: PasswordBaseline)] = []
        var deletes: [(key: String, login: SavedLogin, base: PasswordBaseline)] = []
        var resend: Set<String> = []
        var neverChanges = 0
        // This device's logins, read once when an unknown login arrives.
        var present: [String: SavedLogin]?
        var attemptedRead = false
        for payload in payloads {
            let bucket = payload.site
            remoteCache[bucket] = merged(remoteCache[bucket], payload)
            serverPrint[bucket] = Self.fingerprint(payload.entries)
            for (key, entry) in payload.entries {
                guard let kind = PasswordSyncKey.parse(key), PasswordSyncKey.bucket(for: key) == bucket else { continue }
                let d = digest(forKey: key)
                let same = sameValue(d, entry)   // first: moves a digest made with the previous key over
                let base = state.entries[d]
                let theirs = digest(of: entry)
                let record = PasswordBaseline(digest: theirs, modified: entry.modified, seen: nil, bucket: bucket, pending: false)
                if let base {
                    if entry.modified.timeIntervalSince(base.modified) < -Self.tolerance {
                        // This device's version is newer: it goes (back) to the server.
                        if !base.pending { state.entries[d]?.pending = true }
                        resend.insert(bucket)
                        continue
                    }
                    if abs(entry.modified.timeIntervalSince(base.modified)) <= Self.tolerance {
                        if same {
                            if base.pending { state.entries[d]?.pending = false }
                            continue
                        }
                        // Same time, different content: the same tie-break on every device.
                        if let mine = outgoing[key], mine.wins(over: entry) { resend.insert(bucket); continue }
                    }
                    if same {   // the same content, later: only the time moves
                        state.entries[d] = PasswordBaseline(digest: theirs, modified: entry.modified, seen: base.seen, bucket: bucket, pending: false)
                        outgoing[key] = nil
                        continue
                    }
                }
                switch kind {
                case .never(let origin):
                    // Recorded first: the store's change hook for this write is then no news.
                    state.entries[d] = PasswordBaseline(digest: theirs, modified: entry.modified, seen: options.now(), bucket: bucket, pending: false)
                    outgoing[key] = nil
                    local.setNeverSave(origin, entry.value != nil)
                    neverChanges += 1
                case .login(let origin, let username):
                    if !attemptedRead {
                        attemptedRead = true
                        if let list = await local.savedLogins() {
                            present = Dictionary(list.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
                        }
                    }
                    // A locked or unavailable keychain tells us nothing about local
                    // changes. Retry the bucket before acknowledging a save or delete.
                    guard let present else { state.unapplied.insert(bucket); continue }
                    let here = present[key]
                    if let here, let changed = here.modified, changed.timeIntervalSince(entry.modified) > Self.tolerance {
                        // This device's copy is newer than the incoming change and was changed after
                        // anything the engine recorded of it (its password couldn't be read yet, or a
                        // write nobody told the engine about): it isn't overwritten; a scan sends it
                        // once it can be read.
                        if base == nil { continue }
                        if let base, changed.timeIntervalSince(max(base.seen ?? Self.epoch, base.modified)) > Self.stampSlack { continue }
                    }
                    if let value = entry.value {
                        guard let login = PortableLogin.decode(value), login.origin == origin, login.username == username,
                              !login.password.isEmpty else { continue }
                        saves.append((key, login, record))
                    } else if let here {
                        deletes.append((key, here, record))
                    } else {
                        state.entries[d] = record   // a deletion of something this device doesn't have
                        outgoing[key] = nil
                    }
                }
            }
        }
        var written = 0
        if !saves.isEmpty || !deletes.isEmpty {
            for save in saves { applyingSaves[save.key] = valueDigest(save.login.password) }
            for delete in deletes { applyingDeletes.insert(delete.key) }
            let done = await local.apply(saving: saves.map(\.login), deleting: deletes.map(\.login))
            applyingSaves = [:]
            applyingDeletes = []
            let now = options.now()
            for (key, record) in saves.map({ ($0.key, $0.base) }) + deletes.map({ ($0.key, $0.base) }) {
                // Not written (a locked device, a keychain error): fetched again later, also after a relaunch.
                guard done.contains(key) else { state.unapplied.insert(record.bucket); continue }
                var record = record
                record.seen = now
                state.entries[digest(forKey: key)] = record
                outgoing[key] = nil
                written += 1
            }
            if done.count < saves.count + deletes.count { log?("\(saves.count + deletes.count - done.count) logins not written here yet") }
        }
        appliedCount += written + neverChanges
        markDirty(resend)
        dropValues(Set(payloads.map(\.site)))
        persistSoon()
        if written + neverChanges > 0 { onApplied?(written + neverChanges) }
    }

    /// Deletes logins whose deletion from another device was recorded but not written.
    private func apply(saving: [PortableLogin], deleting: [SavedLogin]) async -> Int {
        for delete in deleting { applyingDeletes.insert(delete.key) }
        let done = await local.apply(saving: saving, deleting: deleting)
        applyingDeletes = []
        return done.count
    }

    private func merged(_ old: SitePayload?, _ new: SitePayload) -> SitePayload {
        guard var merged = old else { return new }
        for (key, entry) in new.entries {
            if let current = merged.entries[key], !entry.wins(over: current), current != entry { continue }
            merged.entries[key] = entry
        }
        return merged
    }

    public func transportRemoteDataWasDeleted(_ transport: LoginSyncTransport) {
        log?("the synced passwords were removed from the server: sync stops on this device")
        resetState()
        state.removedRemotely = true
        persistNow()
        if isRunning {
            isRunning = false
            sendTask?.cancel()
            transport.stop()
        }
        setStatus(.removedRemotely)
        onRemoteRemoved?()
    }

    public func transportNeedsFullResend(_ transport: LoginSyncTransport) {
        remoteCache = [:]
        serverPrint = [:]
        var buckets: Set<String> = []
        for (d, base) in state.entries {
            state.entries[d]?.pending = true
            buckets.insert(base.bucket)
        }
        log?("the server's encrypted data was reset: sending \(buckets.count) records again")
        markDirty(buckets)
    }

    public func transportStartsOver(_ transport: LoginSyncTransport) {
        // Another iCloud account: a first sync with it (start() scans next).
        state = PasswordSyncStateFile(salt: saltInFile ? salt : nil)
        dropPreviousSalt()
        outgoing = [:]
        remoteCache = [:]
        serverPrint = [:]
        persistSoon()
        if isRunning { Task { @MainActor in await self.scan() } }
    }

    public func transport(_ transport: LoginSyncTransport, statusChanged status: LoginSyncStatus) {
        guard isRunning else { return }
        if case .synced(let date) = status { state.lastSync = date; persistSoon() }
        setStatus(status)
    }

    // MARK: Helpers

    private func markDirty(_ buckets: Set<String>) {
        guard !buckets.isEmpty else { return }
        state.dirty.formUnion(buckets)
        persistSoon()
        guard isRunning else { return }
        transport.markChanged(buckets)
        scheduleSend()
    }

    private func scheduleSend() {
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

    private func setStatus(_ new: LoginSyncStatus) {
        guard new != status else { return }
        status = new
        onStatusChange?(new)
    }

    /// One operation at a time (scanning, merging and building payloads all await the store).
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
                _ = self?.save()
            }
        }
        saveTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: task)
    }

    public func persistNow() {
        saveTask?.cancel()
        _ = save()
        stateStore.flush()
    }

    public func transportWillSaveState(_ transport: LoginSyncTransport) -> @Sendable () -> Bool {
        saveTask?.cancel()
        return save()
    }

    /// Hands the state over to be written in the background, if it changed.
    private func save() -> @Sendable () -> Bool {
        saveTask = nil
        state.salt = saltInFile ? salt : nil
        return stateStore.save(state)
    }

    #if DEBUG
    /// Tests: what is recorded for a login key (deleted, change time, pending); no digests.
    public func debugEntry(_ key: String) -> (deleted: Bool, modified: Date, pending: Bool)? {
        state.entries[digest(forKey: key)].map { ($0.isTombstone, $0.modified, $0.pending) }
    }
    public var debugDirty: Set<String> { state.dirty }
    public var debugUnapplied: Set<String> { state.unapplied }
    /// Buckets whose server records (with other devices' passwords) are held in memory.
    public var debugHeldBuckets: Set<String> { Set(remoteCache.keys) }
    public var debugEntryCount: Int { state.entries.count }
    #endif
}
