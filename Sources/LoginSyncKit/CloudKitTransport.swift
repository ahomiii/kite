import CloudKit
import CryptoKit
import Foundation

/// Login sync through the user's private CloudKit database: one custom zone per profile, one
/// record per site. The whole payload is in `encryptedValues` (end-to-end encrypted with keys in
/// the user's iCloud Keychain); records have no other fields and random names, so Apple's servers
/// see neither values nor site names.
///
/// Plain zone operations rather than `CKSyncEngine`, for two reasons (docs/login-sync.md): a
/// running engine with `automaticallySync` on didn't get another engine's later changes in our
/// tests, while the zone's change feed always had them; and Apple rules out several engines on one
/// database in Production, which Kite's profiles (one process each) would be. What is to be sent is
/// kept by `LoginSyncEngine` (its dirty sites), so nothing is lost when a send fails or Kite quits.
@MainActor
public final class CloudKitTransport: LoginSyncTransport {
    public nonisolated static let containerID = "iCloud.com.arturberkovics.kite"
    public nonisolated static let recordType = "SiteLogin"
    private static let payloadField = "payload"
    /// CloudKit takes 400 records / 2 MB per request; payloads are at most 0.9 MB.
    private static let batchBytes = 1_200_000, batchRecords = 100

    public weak var delegate: LoginSyncTransportDelegate?
    /// Diagnostics: counts and error codes only.
    public var log: ((String) -> Void)?
    public let zoneID: CKRecordZone.ID
    private let container: CKContainer
    private var database: CKDatabase { container.privateCloudDatabase }
    private let stateFile: StateFile<CloudKitState>
    private var saved: CloudKitState
    /// Records handed to the engine that it hasn't merged yet: on the disk they count as not fetched.
    private var merging: Set<String> = []
    /// The change token as last saved with nothing left to merge.
    private var settledToken: Data?
    private var ready = false
    private var acceptsNewAccount = false
    private var pending: Set<String> = []
    /// Sites whose server copy the engine has seen in this run (a save replaces the whole record).
    private var seen: Set<String> = []
    private var fetching: Task<Bool, Never>?
    private var sending: Task<Void, Never>?
    private var sendAgain = false
    private var retry: DispatchWorkItem?
    private var failures = 0
    private var accountObserver: NSObjectProtocol?

    public init(zoneName: String, stateURL: URL?, containerID: String = CloudKitTransport.containerID) {
        zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
        container = CKContainer(identifier: containerID)
        stateFile = SyncStatePreload.file(stateURL)
        saved = stateFile.load() ?? CloudKitState()
        settledToken = saved.token
    }

    /// Cached process entitlements (never change during process lifetime).
    private nonisolated static let entitledContainers: Set<String> = {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil),
              let list = value as? [String] else { return [] }
        return Set(list)
        #else
        return []
        #endif
    }()

    /// Whether this process may use the container. Without the entitlement CloudKit traps.
    public nonisolated static func isEntitled(containerID: String = CloudKitTransport.containerID) -> Bool {
        #if os(macOS)
        return entitledContainers.contains(containerID)
        #else
        return true   // the app decides (its Info.plist says whether it was signed for iCloud)
        #endif
    }

    /// Records what changed, in the background. The engine's state goes first: after a crash it may
    /// know more than this file (the records are fetched or sent once more, which changes nothing),
    /// never less (the token would skip changes the engine never recorded).
    private func persist() {
        let engineSaved = delegate?.transportWillSaveState(self)
        var state = saved
        if merging.isEmpty { settledToken = saved.token } else {
            // After a crash these are fetched again, not taken for this device's own saves.
            state.token = settledToken
            for name in merging { state.systemFields[name] = nil }
        }
        stateFile.save(state, if: engineSaved)
    }

    public func flushToDisk() {
        persist()
        stateFile.flush()
    }

    // MARK: Lifecycle

    /// The user turned sync on (again): from now on it belongs to the account signed in now.
    public func adoptCurrentAccount() { acceptsNewAccount = true }

    public func start() async {
        if accountObserver == nil {
            accountObserver = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.accountObserver != nil else { return }
                    self.ready = false   // nothing goes out until it is known whose account this is
                    Task { await self.connect(); await self.fetchChanges(); await self.sendChanges() }
                }
            }
        }
        await connect()
    }

    private func connect() async {
        do {
            switch try await container.accountStatus() {
            case .available: break
            case .noAccount: return report(.noAccount)
            case .restricted: return report(.error("iCloud is restricted on this device"))
            case .temporarilyUnavailable: return report(.error("the iCloud account needs attention in System Settings"))
            default: return failed(nil)
            }
            let account = Self.hash(try await container.userRecordID().recordName)
            if let known = saved.account, known != account {
                guard acceptsNewAccount else { return report(.accountChanged) }
                saved = CloudKitState()
                seen = []
                delegate?.transportStartsOver(self)
            }
            acceptsNewAccount = false
            saved.account = account
            if !saved.zoneMade {
                _ = try await database.save(CKRecordZone(zoneID: zoneID))
                saved.zoneMade = true
            }
            persist()
            ready = accountObserver != nil
            report(.syncing)
        } catch {
            failed(error)
            return
        }
        guard !saved.subscribed else { return }
        // Silent pushes when another device changes the zone.
        let subscription = CKRecordZoneSubscription(zoneID: zoneID, subscriptionID: "changes-\(zoneID.zoneName)")
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info
        do {
            _ = try await database.save(subscription)
            saved.subscribed = true
            persist()
        } catch { log?("no push subscription (\((error as NSError).code)): changes arrive when Kite is used") }
    }

    public func stop() {
        ready = false
        retry?.cancel()
        if let accountObserver { NotificationCenter.default.removeObserver(accountObserver) }
        accountObserver = nil
        flushToDisk()
    }

    public func reset() {
        saved = CloudKitState(account: saved.account)
        pending = []
        seen = []
        flushToDisk()
    }

    // MARK: Fetching

    @discardableResult
    public func fetchChanges() async -> Bool {
        if let fetching { return await fetching.value }
        let task = Task { await self.fetchNow() }
        fetching = task
        let ok = await task.value
        fetching = nil
        if ok, !(saved.duplicates ?? [:]).isEmpty {
            // Merged duplicates wait for a send: the kept record gets everything, then the others go.
            markChanged(Set(saved.duplicates!.keys))
            Task { await self.sendChanges() }
        }
        return ok
    }

    private func fetchNow() async -> Bool {
        if !ready, accountObserver != nil { await connect() }
        guard ready else { return false }
        do {
            var more = true
            while more, ready {
                let token = saved.token.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }
                let changes = try await database.recordZoneChanges(inZoneWith: zoneID, since: token)
                guard ready else { return false }
                let records = changes.modificationResultsByID.values.compactMap { try? $0.get().record }
                // A record that could not be read: the token stays, so the change is fetched again.
                let unread = changes.modificationResultsByID.values.lazy.compactMap { result -> (any Error)? in
                    if case .failure(let error) = result { return error } else { return nil }
                }.first
                // A save of this device comes back in the feed: nothing new.
                let news = records.filter { $0.recordChangeTag == nil || $0.recordChangeTag != known($0.recordID)?.recordChangeTag }
                for deletion in changes.deletions { forget(recordName: deletion.recordID.recordName) }
                if !news.isEmpty {
                    log?("received \(news.count) records")
                    await handOver(news)
                }
                guard ready else { return false }   // stopped meanwhile: fetched again next time
                if let unread { throw unread }
                saved.token = try? NSKeyedArchiver.archivedData(withRootObject: changes.changeToken, requiringSecureCoding: true)
                persist()
                more = changes.moreComing
            }
            failures = 0
            report(.synced(Date()))
            return ready
        } catch let error as CKError where error.code == .changeTokenExpired {
            saved.token = nil
            return await fetchNow()
        } catch {
            failed(error)
            return false
        }
    }

    /// Fetches these sites' records again (and any duplicates of them still waiting to be merged).
    @discardableResult
    public func refetch(sites: Set<String>) async -> Bool {
        if !ready, accountObserver != nil { await connect() }
        guard ready, !sites.isEmpty else { return ready }
        let unread = await fetchRecords(of: sites)
        guard ready else { return false }
        seen.formUnion(sites.subtracting(unread))
        persist()
        return unread.isEmpty
    }

    public func invalidate(sites: Set<String>) { seen.subtract(sites) }

    /// Reads the records of these sites (duplicates first, the kept record last, so the engine
    /// ends with the kept record as the server's copy) and hands them to the engine. Returns the
    /// sites whose records could not be read.
    private func fetchRecords(of sites: Set<String>) async -> Set<String> {
        var siteOf: [String: String] = [:], order: [String] = []
        for site in sites.sorted() {
            for name in (saved.duplicates?[site] ?? []).sorted() { siteOf[name] = site; order.append(name) }
            if let name = saved.recordNames[site], saved.systemFields[name] != nil { siteOf[name] = site; order.append(name) }
        }
        guard !order.isEmpty else { return [] }
        var unread: Set<String> = [], found: [String: CKRecord] = [:]
        for start in stride(from: 0, to: order.count, by: Self.batchRecords) {
            let ids = order[start..<min(start + Self.batchRecords, order.count)].map { CKRecord.ID(recordName: $0, zoneID: zoneID) }
            do {
                for (id, result) in try await database.records(for: ids) {
                    switch result {
                    case .success(let record): found[id.recordName] = record
                    case .failure(let error as CKError) where error.code == .unknownItem:
                        forget(recordName: id.recordName)   // gone on the server: nothing to read
                    case .failure: if let site = siteOf[id.recordName] { unread.insert(site) }
                    }
                }
            } catch {
                for id in ids { if let site = siteOf[id.recordName] { unread.insert(site) } }
            }
        }
        let records = order.compactMap { found[$0] }
        if !records.isEmpty { await handOver(records) }
        return unread
    }

    /// Gives fetched records to the engine, which merges and records them before this returns.
    private func handOver(_ records: [CKRecord]) async {
        let names = Set(records.map(\.recordID.recordName))
        merging.formUnion(names)
        await delegate?.transport(self, received: take(records))
        merging.subtract(names)
        // Stopped meanwhile: the engine may not have merged them, so they are fetched again.
        if !ready { for name in names { saved.systemFields[name] = nil } }
    }

    /// Decodes fetched records and remembers which record belongs to which site.
    private func take(_ records: [CKRecord]) -> [SitePayload] {
        var payloads: [SitePayload] = []
        for record in records {
            guard let data = record.encryptedValues[Self.payloadField] as? Data, let payload = SyncCodec.decode(data) else { continue }
            let name = record.recordID.recordName, site = payload.site
            remember(record)
            if let mine = saved.recordNames[site], mine != name, saved.systemFields[mine] != nil {
                // Two devices made a record for the site at the same time: all keep the smaller name.
                // The other one is deleted only after the engine merged it into the kept record and
                // that was saved: until then it may hold entries the kept record lacks.
                let drop = max(mine, name)
                saved.recordNames[site] = min(mine, name)
                saved.duplicates = saved.duplicates ?? [:]
                saved.duplicates![site, default: []].insert(drop)
                seen.remove(site)   // both are read again before the merged record is sent
                markChanged([site])
            } else {
                saved.recordNames[site] = name
            }
            seen.insert(site)
            payloads.append(payload)
        }
        return payloads
    }

    private func forget(recordName name: String) {
        saved.systemFields[name] = nil
        saved.deletions.remove(name)
        for (site, known) in saved.recordNames where known == name { saved.recordNames[site] = nil; seen.remove(site) }
        for (site, names) in saved.duplicates ?? [:] where names.contains(name) {
            saved.duplicates![site]!.remove(name)
            if saved.duplicates![site]!.isEmpty { saved.duplicates![site] = nil }
        }
    }

    /// The engine has the site's records merged and the kept one is saved (or needed nothing):
    /// its duplicates go.
    private func dropDuplicates(of site: String) {
        guard let names = saved.duplicates?[site] else { return }
        saved.duplicates![site] = nil
        saved.deletions.formUnion(names)
        for name in names { saved.systemFields[name] = nil }
    }

    // MARK: Sending

    public func markChanged(_ sites: Set<String>) { pending.formUnion(sites) }

    public func delete(site: String) {
        pending.remove(site)
        guard let name = saved.recordNames.removeValue(forKey: site) else { return }
        saved.systemFields[name] = nil
        saved.deletions.insert(name)
        persist()
    }

    public func sendChanges() async {
        if let sending { sendAgain = true; return await sending.value }
        let task = Task { repeat { self.sendAgain = false; await self.sendNow() } while self.sendAgain && self.ready }
        sending = task
        await task.value
        sending = nil
    }

    private func sendNow() async {
        guard ready, let delegate else { return }
        do {
            // The engine may not know a record's content (after a launch, or it dropped its copy):
            // fetch it, a save replaces it all. Duplicates of a site are read with it.
            let unseen = pending.filter { site in
                !seen.contains(site) && (saved.recordNames[site].map { saved.systemFields[$0] != nil } ?? false || saved.duplicates?[site] != nil)
            }
            // Sites whose record could not be read now: not sent (a save would replace
            // server data this device never saw), tried again with the next send.
            var unread: Set<String> = []
            defer { pending.formUnion(unread) }
            if !unseen.isEmpty {
                unread = await fetchRecords(of: unseen)
                guard ready else { return }
                seen.formUnion(unseen.subtracting(unread))
                pending.subtract(unread)
            }
            var rounds = 0
            while ready, !pending.isEmpty || !saved.deletions.isEmpty, rounds < 20 {
                rounds += 1
                var records: [CKRecord] = [], payloads: [CKRecord.ID: SitePayload] = [:], bytes = 0
                for site in pending.sorted() where records.count < Self.batchRecords && bytes < Self.batchBytes {
                    pending.remove(site)
                    guard let payload = await delegate.transport(self, payloadFor: site) else {
                        delegate.transport(self, nothingToSendFor: site)
                        dropDuplicates(of: site)   // the kept record already holds everything
                        continue
                    }
                    guard let data = SyncCodec.encodeFitting(payload) else {
                        log?("a record is too large to send")
                        delegate.transport(self, nothingToSendFor: site)
                        continue
                    }
                    let record = record(for: site)
                    record.encryptedValues[Self.payloadField] = data
                    records.append(record)
                    payloads[record.recordID] = payload
                    bytes += data.count
                }
                let deletions = saved.deletions.prefix(Self.batchRecords).map { CKRecord.ID(recordName: $0, zoneID: zoneID) }
                guard !records.isEmpty || !deletions.isEmpty else { continue }
                // The account may have changed while the payloads were made.
                guard ready else { pending.formUnion(payloads.values.map(\.site)); return }
                let result: (saveResults: [CKRecord.ID: Result<CKRecord, any Error>], deleteResults: [CKRecord.ID: Result<Void, any Error>])
                do {
                    result = try await database.modifyRecords(saving: records, deleting: Array(deletions), savePolicy: .ifServerRecordUnchanged, atomically: false)
                } catch {
                    pending.formUnion(payloads.values.map(\.site))
                    throw error
                }
                try await handle(result.saveResults, payloads, delegate)
                for (id, outcome) in result.deleteResults {
                    switch outcome {
                    case .success: saved.deletions.remove(id.recordName)
                    case .failure(let error as CKError) where error.code == .unknownItem: saved.deletions.remove(id.recordName)
                    case .failure(let error): throw error
                    }
                }
                persist()
            }
            persist()
            failures = 0
            report(.synced(Date()))
        } catch {
            failed(error)
        }
    }

    private func handle(_ results: [CKRecord.ID: Result<CKRecord, any Error>], _ payloads: [CKRecord.ID: SitePayload],
                        _ delegate: LoginSyncTransportDelegate) async throws {
        var done: [SitePayload] = [], problem: (any Error)?
        for (id, result) in results {
            guard let payload = payloads[id] else { continue }
            switch result {
            case .success(let record):
                remember(record)
                seen.insert(payload.site)
                dropDuplicates(of: payload.site)
                done.append(payload)
            case .failure(let error):
                pending.insert(payload.site)
                switch (error as? CKError)?.code {
                case .serverRecordChanged:
                    // Another device saved first: its copy is merged, then the result sent.
                    if let server = (error as? CKError)?.serverRecord { await handOver([server]) }
                    else { saved.systemFields[id.recordName] = nil }
                case .unknownItem:
                    saved.systemFields[id.recordName] = nil   // deleted meanwhile: made anew
                default:
                    problem = error
                }
            }
        }
        if !done.isEmpty {
            log?("sent \(done.count) records")
            delegate.transport(self, didSave: done)
        }
        persist()
        if let problem { throw problem }
    }

    private func record(for site: String) -> CKRecord {
        if let name = saved.recordNames[site] {
            let id = CKRecord.ID(recordName: name, zoneID: zoneID)
            return known(id) ?? CKRecord(recordType: Self.recordType, recordID: id)
        }
        let name = UUID().uuidString
        saved.recordNames[site] = name
        return CKRecord(recordType: Self.recordType, recordID: CKRecord.ID(recordName: name, zoneID: zoneID))
    }

    private func remember(_ record: CKRecord) {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        saved.systemFields[record.recordID.recordName] = coder.encodedData
    }

    private func known(_ id: CKRecord.ID) -> CKRecord? {
        guard let data = saved.systemFields[id.recordName], let coder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }

    public func deleteAll() async throws {
        if !ready { await connect() }
        do {
            _ = try await database.modifyRecordZones(saving: [], deleting: [zoneID]).deleteResults[zoneID]?.get()
        } catch let error as CKError where Self.contains(error, [.zoneNotFound, .userDeletedZone]) {}   // gone already
        reset()
    }

    // MARK: Problems

    private func failed(_ error: (any Error)?) {
        guard accountObserver != nil else { return }   // stopped
        let ck = error as? CKError
        log?("iCloud error \(ck?.code.rawValue ?? -1)")
        if let ck, Self.contains(ck, [.zoneNotFound, .userDeletedZone]) {
            if (ck.userInfo[CKErrorUserDidResetEncryptedDataKey] as? NSNumber)?.boolValue == true {
                // The account's encrypted data was reset (iCloud Keychain): nothing on the server can be read any more.
                reset()
                delegate?.transportNeedsFullResend(self)
                scheduleRetry(after: 2)
            } else if saved.zoneMade {
                delegate?.transportRemoteDataWasDeleted(self)
            }
            ready = false
            return
        }
        if let ck, let status = Self.status(for: ck) {
            report(status)
            if status == .encryptionUnavailable || status == .noAccount { ready = false }
        } else {
            report(.error("iCloud can’t be reached; it is tried again"))
        }
        failures += 1
        scheduleRetry(after: ck?.retryAfterSeconds ?? min(900, 15 * pow(2, Double(min(failures, 7)))))
    }

    private func scheduleRetry(after seconds: TimeInterval) {
        retry?.cancel()
        let task = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.accountObserver != nil else { return }
                Task { await self.fetchChanges(); await self.sendChanges() }
            }
        }
        retry = task
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: task)
    }

    private static func contains(_ error: CKError, _ codes: Set<CKError.Code>) -> Bool {
        codes.contains(error.code) || (error.partialErrorsByItemID ?? [:]).values.contains { ($0 as? CKError).map { codes.contains($0.code) } ?? false }
    }

    /// Problems the user has to know about. Secrets are only ever in `encryptedValues`: without
    /// end-to-end encryption the save fails and nothing is sent.
    static func status(for error: CKError) -> LoginSyncStatus? {
        let all = [error as NSError] + (error.partialErrorsByItemID ?? [:]).values.map { $0 as NSError }
        let text = all.map { "\($0.localizedDescription) \(($0.userInfo[NSUnderlyingErrorKey] as? NSError)?.localizedDescription ?? "")" }.joined().lowercased()
        if ["pcs", "encrypt", "keychain", "manatee"].contains(where: text.contains) { return .encryptionUnavailable }
        if contains(error, [.notAuthenticated]) { return .noAccount }
        if contains(error, [.accountTemporarilyUnavailable]) { return .error("the iCloud account needs attention in System Settings") }
        if contains(error, [.managedAccountRestricted]) { return .error("iCloud is restricted on this device") }
        if contains(error, [.badContainer, .missingEntitlement, .permissionFailure]) { return .unavailable("This copy of Kite can’t use iCloud") }
        if contains(error, [.quotaExceeded]) { return .storageFull }
        // Production has no record type until its schema is deployed (docs/login-sync.md).
        if text.contains("schema") || text.contains("record type") { return .error("iCloud isn’t set up for Kite yet (schema not deployed)") }
        return nil
    }

    private func report(_ status: LoginSyncStatus) { delegate?.transport(self, statusChanged: status) }

    private static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    #if DEBUG
    public func serverRecord(for site: String) async throws -> CKRecord? {
        guard let name = saved.recordNames[site] else { return nil }
        return try await database.record(for: CKRecord.ID(recordName: name, zoneID: zoneID))
    }

    /// Zones on the server whose name starts with `prefix`; `delete` removes them (test clean-up).
    public func zones(prefix: String, delete: Bool = false) async -> [String] {
        let zones = ((try? await database.allRecordZones()) ?? []).map(\.zoneID).filter { $0.zoneName.hasPrefix(prefix) }
        if delete, !zones.isEmpty { _ = try? await database.modifyRecordZones(saving: [], deleting: zones) }
        return zones.map(\.zoneName)
    }
    #endif
}

/// What `CloudKitTransport` keeps between launches.
struct CloudKitState: StoredState {
    var token: Data?                            // the zone's change token
    var zoneMade = false
    var subscribed = false
    var recordNames: [String: String] = [:]     // site → record name
    var systemFields: [String: Data] = [:]      // record name → system fields (no values)
    var deletions: Set<String> = []             // record names to delete
    /// site → records another device made for the same site at the same time: deleted once the
    /// engine has merged them into the kept record and that was saved (or needed nothing).
    var duplicates: [String: Set<String>]?
    var account: String?                        // SHA-256 of the iCloud user the data belongs to

    struct Change: Codable, Sendable {
        var recordNames: DictionaryChange<String>
        var systemFields: DictionaryChange<Data>
        /// Everything but the two (small).
        var rest: CloudKitState
    }

    func change(since old: CloudKitState) -> StateChange<Change> {
        guard self != old else { return .none }
        var rest = self
        rest.recordNames = [:]
        rest.systemFields = [:]
        return .part(Change(recordNames: DictionaryChange(from: old.recordNames, to: recordNames),
                            systemFields: DictionaryChange(from: old.systemFields, to: systemFields), rest: rest))
    }

    mutating func apply(_ change: Change) {
        var new = change.rest
        (new.recordNames, new.systemFields) = (recordNames, systemFields)
        change.recordNames.apply(to: &new.recordNames)
        change.systemFields.apply(to: &new.systemFields)
        self = new
    }
}
