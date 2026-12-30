import Foundation
import CryptoKit

/// A stand-in for CloudKit in tests: devices (Kite processes, or engines in one process) share a
/// folder. One sealed file per record (ChaCha20-Poly1305, so even fake test cookies never lie in
/// the clear), with a version number for CloudKit-like conflicts: a save based on an older
/// version fails and hands the newer copy to the engine, which merges and sends again. Other
/// devices notice changes by polling (CloudKit's push), and the zone can be deleted. With a
/// `stateURL` it remembers what it fetched across launches (CloudKit's change token), and
/// `uniqueRecordNames` makes duplicate records for a site possible, as in CloudKit.
@MainActor
public final class FolderTransport: LoginSyncTransport {
    public weak var delegate: LoginSyncTransportDelegate?
    public let folder: URL
    private let key: SymmetricKey
    private let stateURL: URL?
    private var saved = Saved()
    private var zoneID: String?
    private var pending: Set<String> = []
    /// Sites whose current file the engine has been handed in this run (a save replaces it all).
    private var seen: Set<String> = []
    private var timer: DispatchSourceTimer?
    private var lastListing: [String: Date] = [:]
    private var sending = false
    private var fetching: Task<Bool, Never>?
    public var pollInterval: TimeInterval = 0.4
    /// Tests: false acts like an account without end-to-end encryption, where CloudKit refuses
    /// to save `encryptedValues`: nothing is written and the status says so.
    public var encryptionAvailable = true
    /// Tests: true acts like CloudKit's record names, random per device that creates a record, so
    /// two devices that send a site before either fetched the other's make two records for it
    /// (kept: the smaller name, as `CloudKitTransport` does). false: one file per site.
    public var uniqueRecordNames = false
    /// Tests: fetches fail (iCloud can't be reached).
    public var fetchFails = false
    /// Statistics for tests.
    public private(set) var saves = 0
    public private(set) var conflicts = 0

    /// What a device keeps between launches, like `CloudKitTransport`'s change token and record names.
    private struct Saved: Codable {
        var known: [String: Int] = [:]              // file → version this device last saw
        var recordNames: [String: String] = [:]     // site → file
        var duplicates: [String: Set<String>] = [:] // site → files to delete once merged
        var deletions: Set<String> = []             // files to delete
        var zoneID: String?
    }

    /// `stateURL`: where the transport keeps what it fetched across launches (nil: memory only,
    /// so every launch fetches everything again).
    public init(folder: URL, secret: String, stateURL: URL? = nil) {
        self.folder = folder
        self.stateURL = stateURL
        key = SymmetricKey(data: SHA256.hash(data: Data(("kite-login-sync-test|" + secret).utf8)))
        if let stateURL, let data = try? Data(contentsOf: stateURL), let state = try? PropertyListDecoder().decode(Saved.self, from: data) {
            saved = state
            zoneID = state.zoneID
        }
    }

    private struct Sealed: Codable { var version: Int; var site: String; var payload: Data }

    private static func file(for site: String) -> String {
        SHA256.hash(data: Data(site.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined() + ".rec"
    }

    private func fileName(for site: String) -> String {
        if let name = saved.recordNames[site] { return name }
        let name = uniqueRecordNames ? "r-" + UUID().uuidString.lowercased() + ".rec" : Self.file(for: site)
        saved.recordNames[site] = name
        return name
    }

    private var zoneFile: URL { folder.appendingPathComponent("zone.id") }
    private var lockFile: URL { folder.appendingPathComponent(".lock") }

    private func persist() {
        guard let stateURL else { return }
        saved.zoneID = zoneID
        guard let data = try? PropertyListEncoder().encode(saved) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }

    private func withLock<T>(_ body: () -> T) -> T {
        let fd = open(lockFile.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return body() }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }
        return body()
    }

    private func read(_ name: String) -> Sealed? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
              let box = try? ChaChaPoly.SealedBox(combined: data),
              let plain = try? ChaChaPoly.open(box, using: key) else { return nil }
        return try? JSONDecoder().decode(Sealed.self, from: plain)
    }

    private func write(_ sealed: Sealed, to name: String) -> Bool {
        guard let plain = try? JSONEncoder().encode(sealed), let box = try? ChaChaPoly.seal(plain, using: key) else { return false }
        do { try box.combined.write(to: folder.appendingPathComponent(name), options: .atomic) } catch { return false }
        return true
    }

    public func start() async {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        withLock {
            if let id = try? String(contentsOf: zoneFile, encoding: .utf8) {
                if zoneID == nil { zoneID = id }
            } else {
                let id = UUID().uuidString
                try? id.write(to: zoneFile, atomically: true, encoding: .utf8)
                zoneID = id
            }
        }
        persist()
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.listingChanged() else { return }
                Task { @MainActor in await self.fetchChanges() }
            }
        }
        timer.resume()
        self.timer = timer
        delegate?.transport(self, statusChanged: .syncing)
    }

    public func stop() {
        timer?.cancel()
        timer = nil
        persist()
    }

    private func listing() -> [String: Date] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var out: [String: Date] = [:]
        for name in names where name.hasSuffix(".rec") || name == "zone.id" {
            let date = (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)[.modificationDate]) as? Date
            out[name] = date ?? .distantPast
        }
        return out
    }

    private func listingChanged() -> Bool { listing() != lastListing }

    @discardableResult
    public func fetchChanges() async -> Bool {
        if let fetching { return await fetching.value }
        let task = Task { await self.fetchNow() }
        fetching = task
        let ok = await task.value
        fetching = nil
        return ok
    }

    private func fetchNow() async -> Bool {
        if fetchFails {
            delegate?.transport(self, statusChanged: .error("iCloud can’t be reached; it is tried again"))
            return false
        }
        lastListing = listing()
        let currentZone = try? String(contentsOf: zoneFile, encoding: .utf8)
        if let zoneID, currentZone != zoneID {
            // The zone was deleted (and maybe made again) by another device.
            self.zoneID = currentZone
            saved = Saved()
            pending = []
            seen = []
            persist()
            delegate?.transportRemoteDataWasDeleted(self)
            return false
        }
        // Files gone since the last fetch: deleted by another device.
        for name in saved.known.keys where lastListing[name] == nil { forget(name) }
        var received: [SitePayload] = []
        for name in lastListing.keys.sorted() where name.hasSuffix(".rec") {
            guard let sealed = read(name), sealed.version != saved.known[name], let payload = SyncCodec.decode(sealed.payload) else { continue }
            saved.known[name] = sealed.version
            take(name, site: sealed.site)
            received.append(payload)
        }
        persist()
        if !received.isEmpty { await delegate?.transport(self, received: received) }
        delegate?.transport(self, statusChanged: .synced(Date()))
        if !saved.duplicates.isEmpty {
            markChanged(Set(saved.duplicates.keys))
            Task { await self.sendChanges() }
        }
        return true
    }

    /// Remembers which file belongs to which site; a second file for a site is a duplicate.
    private func take(_ name: String, site: String) {
        if let mine = saved.recordNames[site], mine != name, saved.known[mine] != nil {
            let drop = max(mine, name)
            saved.recordNames[site] = min(mine, name)
            saved.duplicates[site, default: []].insert(drop)
            seen.remove(site)
            markChanged([site])
        } else {
            saved.recordNames[site] = name
        }
        seen.insert(site)
        if saved.duplicates[site] != nil { seen.remove(site) }
    }

    private func forget(_ name: String) {
        saved.known[name] = nil
        saved.deletions.remove(name)
        for (site, file) in saved.recordNames where file == name { saved.recordNames[site] = nil; seen.remove(site) }
        for (site, files) in saved.duplicates where files.contains(name) {
            saved.duplicates[site]!.remove(name)
            if saved.duplicates[site]!.isEmpty { saved.duplicates[site] = nil }
        }
    }

    @discardableResult
    public func refetch(sites: Set<String>) async -> Bool {
        guard !fetchFails else { return false }
        await readAgain(sites)
        return true
    }

    public func invalidate(sites: Set<String>) { seen.subtract(sites) }

    /// Hands the engine these sites' current files: duplicates first, the kept one last.
    private func readAgain(_ sites: Set<String>) async {
        var received: [SitePayload] = []
        for site in sites.sorted() {
            var names = (saved.duplicates[site] ?? []).sorted()
            if let name = saved.recordNames[site] { names.append(name) }
            for name in names {
                guard let sealed = read(name), let payload = SyncCodec.decode(sealed.payload) else {
                    if !FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) { forget(name) }
                    continue
                }
                saved.known[name] = sealed.version
                take(name, site: sealed.site)
                received.append(payload)
            }
            if saved.recordNames[site] != nil { seen.insert(site) }
        }
        persist()
        if !received.isEmpty { await delegate?.transport(self, received: received) }
        for site in sites where saved.recordNames[site] != nil { seen.insert(site) }
    }

    private func dropDuplicates(of site: String) {
        guard let names = saved.duplicates.removeValue(forKey: site) else { return }
        saved.deletions.formUnion(names)
    }

    public func markChanged(_ sites: Set<String>) { pending.formUnion(sites) }

    public func sendChanges() async {
        guard !sending else { return }
        guard encryptionAvailable else {
            delegate?.transport(self, statusChanged: .encryptionUnavailable)
            return
        }
        sending = true
        defer { sending = false }
        var rounds = 0
        while !pending.isEmpty || !saved.deletions.isEmpty, rounds < 5 {
            rounds += 1
            // The engine may not hold a file's content (after a launch, or it dropped its copy).
            let unseen = pending.filter { !seen.contains($0) && (saved.recordNames[$0] != nil || saved.duplicates[$0] != nil) }
            if !unseen.isEmpty { await readAgain(unseen) }
            let sites = pending
            pending = []
            for site in sites.sorted() {
                guard let delegate else { return }
                guard let payload = await delegate.transport(self, payloadFor: site) else {
                    delegate.transport(self, nothingToSendFor: site)
                    dropDuplicates(of: site)
                    continue
                }
                guard let data = SyncCodec.encodeFitting(payload) else {
                    delegate.transport(self, nothingToSendFor: site)
                    continue
                }
                let name = fileName(for: site)
                var conflict: Sealed?
                let wrote: Bool = withLock {
                    let current = read(name)
                    if let current, current.version != saved.known[name] { conflict = current; return false }
                    let version = (current?.version ?? 0) + 1
                    guard write(Sealed(version: version, site: site, payload: data), to: name) else { return false }
                    saved.known[name] = version
                    return true
                }
                if wrote {
                    saves += 1
                    seen.insert(site)
                    dropDuplicates(of: site)
                    lastListing = listing()
                    delegate.transport(self, didSave: [payload])
                } else if let conflict, let theirs = SyncCodec.decode(conflict.payload) {
                    // Like CloudKit's serverRecordChanged: merge the newer copy, then send again.
                    conflicts += 1
                    saved.known[name] = conflict.version
                    await delegate.transport(self, received: [theirs])
                    pending.insert(site)
                }
            }
            for name in saved.deletions {
                withLock { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
                saved.known[name] = nil
            }
            saved.deletions = []
            lastListing = listing()
            persist()
        }
        delegate?.transport(self, statusChanged: .synced(Date()))
    }

    public func delete(site: String) {
        pending.remove(site)
        guard let name = saved.recordNames.removeValue(forKey: site) else { return }
        saved.deletions.insert(name)
        persist()
    }

    public func deleteAll() async throws {
        withLock {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasSuffix(".rec") {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
            let id = UUID().uuidString
            try? id.write(to: zoneFile, atomically: true, encoding: .utf8)
            zoneID = id
        }
        saved = Saved()
        pending = []
        seen = []
        lastListing = listing()
        persist()
    }

    public func reset() {
        saved = Saved()
        pending = []
        seen = []
        zoneID = try? String(contentsOf: zoneFile, encoding: .utf8)
        persist()
    }
}
