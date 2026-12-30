import Foundation
import WebKit

/// Salted 64-bit keys for hosts and URLs (docs/predict-nets/netd.md). The salt is the shared
/// `Predict.directory/salt` (8 random bytes, created once by whichever part needs it first,
/// never overwritten; `Predict.forget()` deletes it, so every old key means nothing).
enum PredictHash {
    enum Tag: UInt8 { case host = 16, url = 17 }

    /// FNV-1a 64 over the salt, a tag and the text, then a SplitMix finaliser (the same
    /// construction as SearchPredictorStats.key, another tag space). Never 0 (0 is "none").
    static func key(_ tag: Tag, _ text: String, salt: UInt64) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        @inline(__always) func mix(_ byte: UInt8) { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
        withUnsafeBytes(of: salt.littleEndian) { for byte in $0 { mix(byte) } }
        mix(tag.rawValue)
        for byte in text.utf8 { mix(byte) }
        hash ^= hash >> 30
        hash &*= 0xBF58_476D_1CE4_E5B9
        hash ^= hash >> 27
        hash &*= 0x94D0_49BB_1331_11EB
        hash ^= hash >> 31
        return hash == 0 ? 1 : hash
    }

    /// Lowercased host without "www." ("" for a URL without a host).
    static func bareHost(_ url: URL) -> String {
        let host = url.host?.lowercased() ?? ""
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// The URL text that is hashed: scheme, host, port, path and query, no fragment.
    static func urlText(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        if components?.user != nil || components?.password != nil {   // as history keeps it (URL.withoutSignIn)
            components?.user = nil
            components?.password = nil
        }
        let host = components?.host?.lowercased()
        components?.host = host
        return components?.string ?? url.absoluteString
    }

    static func hostKey(_ url: URL, salt: UInt64) -> UInt64 { key(.host, bareHost(url), salt: salt) }
    static func hostKey(bareHost: String, salt: UInt64) -> UInt64 { key(.host, bareHost.lowercased(), salt: salt) }
    static func urlKey(_ url: URL, salt: UInt64) -> UInt64 { key(.url, urlText(url), salt: salt) }

    /// Reads the salt in `directory`, creating it if there is none (without overwriting one
    /// another part just made). File I/O: off the main thread.
    static func loadSalt(in directory: URL) -> UInt64 {
        let url = directory.appendingPathComponent("salt")
        func read() -> UInt64? {
            guard let data = try? Data(contentsOf: url), data.count == 8 else { return nil }
            return UInt64(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
        }
        if let existing = read() { return existing }
        let value = UInt64.random(in: .min ... .max)
        let data = withUnsafeBytes(of: value.littleEndian) { Data($0) }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if (try? data.write(to: url, options: .withoutOverwriting)) == nil, let existing = read() { return existing }
        return value
    }
}

/// How a navigation was opened.
enum NavHow: UInt8, CaseIterable, Sendable {
    case typed = 1, link, newTab, bookmark, backForward, reload, tabSwitch, other

    /// The policy decision's navigation type (form submissions count as links).
    init(_ type: WKNavigationType) {
        switch type {
        case .linkActivated, .formSubmitted, .formResubmitted: self = .link
        case .backForward: self = .backForward
        case .reload: self = .reload
        default: self = .other
        }
    }
}

struct NavRecord: Sendable, Equatable {
    /// Seconds since 2001-01-01 UTC (whole seconds).
    var time: TimeInterval
    /// Local offset from UTC at that time, seconds.
    var utcOffset: Int
    var host: UInt64
    var url: UInt64
    /// The host the tab showed before (0: none, a new tab).
    var previousHost: UInt64
    /// The host of the page that opened the tab (0: none / unknown).
    var opener: UInt64
    var how: NavHow
    /// Seeded from another browser's history (`seed`).
    var imported: Bool = false

    /// Seconds since 2001-01-01 in local time: day and hour come from it.
    var localTime: TimeInterval { time + TimeInterval(utcOffset) }
}


/// The navigation journal (docs/predict-nets/netd.md): one record per committed top-level
/// navigation of a normal tab (and per switch to another tab's site), Performance mode only.
/// History.sqlite keeps per-URL totals (and bare visit times, for clearing a range); this keeps the
/// timeline Net D learns from.
///
/// A record: time, the local UTC offset, salted keys of the bare host and the URL, how it was
/// opened, the key of the host the tab showed before, and the opener's host. No text.
///
/// File: `Predict.directory/nav.journal`, a `SampleStore` ring of `capacity` records
/// (17 Float32 each: a 64-bit key is three exact 22/22/20-bit chunks, the time two 16-bit
/// halves of whole seconds since 2001), crash-safe like every SampleStore. Written on one
/// utility queue; `Predict.forget()` removes it.
///
/// Hooks (main session):
/// - the address bar / command bar opening a typed URL or search, a bookmark, a new tab page
///   tile: `NavJournal.shared.expect(.typed / .bookmark / .newTab, tabID: tab.id)` before the
///   load starts;
/// - the navigation-policy allow branch (main frame): `noteNavigationAction(action.navigationType, tabID:)`;
/// - `Tab.didCommit`: `record(url: webView.url, previousURL: <committedURL before>, tabID: id)`
///   when `NavJournal.mayRecord(tab:)`;
/// - `Preloader.didAdopt`: `expect(how, tabID:)` is already set by the bar; the adopted page
///   commits no new navigation, so call `record(url:how:previousURL:tabID:)` there;
/// - selecting another tab: `noteTabSwitch(to: tab.url)` when `mayRecord(tab:)`.
@MainActor
final class NavJournal {
    static let shared = NavJournal()

    typealias How = NavHow
    typealias Record = NavRecord
    typealias ImportedVisit = NavImportedVisit

    nonisolated static let fileName = "nav.journal"
    nonisolated static let width = 17
    nonisolated static let capacity = 20_000

    // MARK: Clock and hooks the self-tests replace

    var now: @MainActor () -> Date = { Date() }
    /// Observers told after each record (Net D counts new rows, drops its context cache).
    private var observers: [@MainActor (Record) -> Void] = []
    func onRecord(_ observer: @escaping @MainActor (Record) -> Void) { observers.append(observer) }

    // MARK: State

    nonisolated private let files: NavJournalFiles
    /// The salt, on the main actor once the files' queue has read it (nil before).
    private(set) var salt: UInt64?
    private var saltRequested = false
    /// What the next commit in a tab was opened as (bar, bookmark, new tab page; policy).
    private var expected: [UUID: (how: How, at: Date)] = [:]
    /// The last two distinct hosts the user was on (bare host keys, memory only), newest first,
    /// and when the last record was.
    private(set) var recentHosts: [UInt64] = []
    private(set) var lastRecordAt: Date?
    /// This run's URLs per bare-host key, with how often each was committed (memory only):
    /// Net D's guess is turned back into a URL from here when history has nothing.
    private var runURLs: [UInt64: [URL: Int]] = [:]
    private var observing = false

    private init() { files = NavJournalFiles(directory: Predict.directory) }

    /// Records may be written now: Balanced or Performance, not an agent's headless run, not a benchmark.
    static var enabled: Bool { Predict.mode.learns && !AgentHeadless.isHidden && !Bench.enabled }

    /// Rules 2 and 3: a normal tab of a normal window, not an agent's.
    static func mayRecord(tab: Tab, in model: BrowserModel) -> Bool {
        !tab.isPrivate && !model.isPrivate && tab.agentClient == nil
            && !AgentHeadless.isAgentModel(model) && !model.isAgentTab(tab)
    }

    private func startObserving() {
        guard !observing else { return }
        observing = true
        NextSiteNet.shared.attach()
        NextSiteNet.shared.load()
        Predict.onForget { NavJournal.shared.forgetInMemory() }
        Predict.onModeChange { mode in
            if !mode.learns { NavJournal.shared.dropInMemory() }
        }
    }

    /// Loads the salt (once): until then records are hashed on the files' queue anyway.
    func prepare() {
        guard Self.enabled else { return }
        startObserving()
        guard salt == nil, !saltRequested else { return }
        saltRequested = true
        files.loadSalt { salt in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let journal = NavJournal.shared
                    journal.saltRequested = false
                    if let salt, Self.enabled { journal.salt = salt }
                }
            }
        }
    }

    // MARK: Hooks

    /// The bar, a bookmark or a new tab page tile is about to load in `tabID`.
    func expect(_ how: How, tabID: UUID) {
        guard Self.enabled else { return }
        expected[tabID] = (how, now())
    }

    /// The bar or a bookmark opened its page in a new tab (`newTab`) instead of `old`, the tab it
    /// was asked from: what was expected for `old` belongs to the new tab's first load.
    func carryExpectation(from old: UUID, to newTab: UUID) {
        guard Self.enabled, let pending = expected[old], [How.typed, .newTab, .bookmark].contains(pending.how) else { return }
        expected[old] = nil
        expected[newTab] = pending
    }

    /// The navigation-policy allow branch of a tab's main frame. A link, Back/Forward or reload
    /// replaces what was expected; a programmatic load (`.other`) keeps it (the bar's own load).
    func noteNavigationAction(_ type: WKNavigationType, tabID: UUID) {
        guard Self.enabled else { return }
        let how = How(type)
        if how == .other, let pending = expected[tabID], now().timeIntervalSince(pending.at) < 30 { return }
        expected[tabID] = (how, now())
    }

    /// A committed top-level navigation of a normal tab (the caller checked `mayRecord`).
    /// `how` nil: what `expect` / `noteNavigationAction` said for the tab (within 30 s), else
    /// `.other`. Costs a few string operations on the main thread; hashing and the write run
    /// on the files' queue.
    func record(url: URL?, how: How? = nil, previousURL: URL?, opener: URL? = nil, tabID: UUID? = nil, preloaded: Bool? = nil) {
        guard Self.enabled else { return }
        var resolved = how ?? .other
        if let tabID, let pending = expected.removeValue(forKey: tabID), how == nil,
           now().timeIntervalSince(pending.at) < 30 {
            resolved = pending.how
        }
        guard let url, Self.isWeb(url) else { return }
        prepare()
        let date = now()
        if let preloaded { PreloadMetrics.navigation(resolved, adopted: preloaded) }
        let previous = previousURL.flatMap { Self.isWeb($0) ? $0 : nil }
        let openerURL = opener.flatMap { Self.isWeb($0) ? $0 : nil }
        write(url: url, how: resolved, previous: previous, opener: openerURL, date: date)
    }

    /// The user selected another tab showing `url` (a normal tab): its site is where they are now.
    /// Recorded only when the site differs from the last one.
    func noteTabSwitch(to url: URL?) {
        guard Self.enabled, let url, Self.isWeb(url) else { return }
        prepare()
        if let salt, let last = recentHosts.first, PredictHash.hostKey(url, salt: salt) == last { return }
        write(url: url, how: .tabSwitch, previous: nil, opener: nil, date: now())
    }

    private func write(url: URL, how: How, previous: URL?, opener: URL?, date: Date) {
        let offset = TimeZone.current.secondsFromGMT(for: date)
        let host = PredictHash.bareHost(url), urlText = PredictHash.urlText(url)
        let previousHost = previous.map(PredictHash.bareHost), openerHost = opener.map(PredictHash.bareHost)
        let time = date.timeIntervalSinceReferenceDate.rounded(.down)
        if let salt {
            let record = Record(time: time, utcOffset: offset, host: PredictHash.key(.host, host, salt: salt),
                                url: PredictHash.key(.url, urlText, salt: salt),
                                previousHost: previousHost.map { PredictHash.key(.host, $0, salt: salt) } ?? 0,
                                opener: openerHost.map { PredictHash.key(.host, $0, salt: salt) } ?? 0, how: how)
            remember(record, url: url)
            files.append([record])
        } else {
            // Salt not read yet: the queue hashes (it reads the salt first).
            files.appendHashing(host: host, url: urlText, previous: previousHost, opener: openerHost,
                                time: time, offset: offset, how: how) { record in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let record, Self.enabled else { return }
                        NavJournal.shared.remember(record, url: url)
                    }
                }
            }
        }
    }

    private func remember(_ record: Record, url: URL?) {
        if recentHosts.first != record.host {
            recentHosts.removeAll { $0 == record.host }
            recentHosts.insert(record.host, at: 0)
            if recentHosts.count > 2 { recentHosts.removeLast(recentHosts.count - 2) }
        }
        lastRecordAt = Date(timeIntervalSinceReferenceDate: record.time)
        if record.how != .tabSwitch, let url {
            if runURLs[record.host] == nil, runURLs.count >= 500 { runURLs.removeAll() }
            runURLs[record.host, default: [:]][url, default: 0] += 1
        }
        for observer in observers { observer(record) }
    }

    /// This run's most often committed URL on the host with this key (memory only).
    func runURL(forHostKey key: UInt64) -> URL? {
        runURLs[key]?.max { $0.value < $1.value }?.key
    }

    nonisolated static func isWeb(_ url: URL) -> Bool {
        (url.scheme == "https" || url.scheme == "http") && !(url.host ?? "").isEmpty
    }

    // MARK: Reading

    /// Every record, oldest first (sorted by time), on the files' queue; completion there.
    nonisolated func readAll(_ completion: @escaping @Sendable ([Record]) -> Void) {
        files.readAll(completion)
    }

    /// The files' queue: Net D trains on it too (one training at a time, after queued writes).
    nonisolated var queue: DispatchQueue { files.queue }

    /// Bumped by every forget: work asked before one must not write after it.
    nonisolated var generation: Int { files.currentGeneration }

    /// Runs `body` (a write of a part keyed by this journal's salt) unless a forget happened
    /// since `asked`; a forget during it waits for its end.
    nonisolated func whenCurrent(_ asked: Int, _ body: () -> Void) { files.ifCurrent(asked, body) }

    // MARK: Seeding from an import

    /// Visits read from another browser's history (`NavJournal.importVisits`), oldest first.
    /// Written as imported records (only those older than the journal's first record, so the
    /// ring stays in time order on its first lap). Performance only.
    func seed(_ visits: [ImportedVisit]) {
        guard Self.enabled, !visits.isEmpty else { return }
        prepare()
        files.seed(visits)
    }

    // MARK: Forgetting

    private func forgetInMemory() {
        files.invalidate()
        dropInMemory()
    }

    private func dropInMemory() {
        salt = nil
        saltRequested = false
        expected = [:]
        recentHosts = []
        runURLs = [:]
        lastRecordAt = nil
    }

    /// Quit: waits for queued writes.
    func flush() { files.queue.sync {} }

    #if DEBUG
    /// Self-tests: appends ready-made records (synthetic users) as if they had been recorded.
    func appendForTesting(_ records: [Record]) {
        for record in records { remember(record, url: nil) }
        files.append(records)
    }
    func drainForTesting() { files.queue.sync {} }
    var fileURL: URL { files.url }
    #endif

    // MARK: Encoding

    nonisolated private static func put(_ key: UInt64, into row: inout [Float]) {
        row.append(Float(key & 0x3F_FFFF))
        row.append(Float((key >> 22) & 0x3F_FFFF))
        row.append(Float(key >> 44))
    }

    nonisolated private static func key(_ row: UnsafeBufferPointer<Float>, _ at: Int) -> UInt64 {
        UInt64(row[at]) | UInt64(row[at + 1]) << 22 | UInt64(row[at + 2]) << 44
    }

    nonisolated static func encode(_ record: Record) -> [Float] {
        let seconds = UInt32(clamping: Int64(max(0, record.time)))
        var row: [Float] = [Float(seconds >> 16), Float(seconds & 0xFFFF)]
        row.reserveCapacity(width)
        put(record.host, into: &row)
        put(record.url, into: &row)
        put(record.previousHost, into: &row)
        put(record.opener, into: &row)
        row.append(Float(max(-56, min(56, record.utcOffset / 900))))
        row.append(Float(record.how.rawValue))
        row.append(record.imported ? 1 : 0)
        return row
    }

    nonisolated static func decodeAll(_ stored: (rows: Int, values: [Float])) -> [Record] {
        var records: [Record] = []
        records.reserveCapacity(stored.rows)
        stored.values.withUnsafeBufferPointer { values in
            for row in 0..<stored.rows {
                let r = UnsafeBufferPointer(rebasing: values[(row * width)..<((row + 1) * width)])
                // Only the UTC offset (column 14) may be negative: the others become unsigned
                // integers, which a negative value would trap.
                guard r.indices.allSatisfy({ r[$0] >= ($0 == 14 ? -64 : 0) && r[$0] < 4_194_304 && r[$0] == r[$0].rounded() }),
                      let how = How(rawValue: UInt8(clamping: Int(max(0, r[15])))) else { continue }
                let seconds = TimeInterval(UInt32(r[0]) << 16 | UInt32(r[1]))
                records.append(Record(time: seconds, utcOffset: Int(r[14]) * 900, host: key(r, 2), url: key(r, 5),
                                      previousHost: key(r, 8), opener: key(r, 11), how: how, imported: r[16] == 1))
            }
        }
        // Imported records sit after newer ones on the ring's first lap: time order for readers.
        if zip(records, records.dropFirst()).contains(where: { $0.time > $1.time }) {
            records.sort { $0.time < $1.time }
        }
        return records
    }
}

// MARK: Files

/// The journal file, touched only on `queue`. `invalidate()` (Predict.forget) bumps the
/// generation: nothing asked before it is written after it.
final class NavJournalFiles: @unchecked Sendable {
    let directory: URL
    let url: URL
    let queue = DispatchQueue(label: "kite.predict.journal", qos: .utility)
    private let lock = NSLock()
    private let ioLock = NSLock()
    private var generation = 0
    /// Only on `queue`.
    private var store: SampleStore?
    private var salt: UInt64?

    init(directory: URL) {
        self.directory = directory
        url = directory.appendingPathComponent(NavJournal.fileName)
    }

    func invalidate() {
        lock.withLock { generation += 1 }
        ioLock.withLock {}
        queue.async { self.store = nil; self.salt = nil }
    }

    var currentGeneration: Int { lock.withLock { generation } }

    func ifCurrent(_ asked: Int, _ body: () -> Void) {
        ioLock.withLock { if currentGeneration == asked { body() } }
    }

    private func sampleStore() -> SampleStore {
        if let store { return store }
        let made = SampleStore(url: url, width: NavJournal.width, capacity: NavJournal.capacity)
        store = made
        return made
    }

    private func currentSalt() -> UInt64 {
        if let salt { return salt }
        let loaded = PredictHash.loadSalt(in: directory)
        salt = loaded
        return loaded
    }

    func loadSalt(_ completion: @escaping @Sendable (UInt64?) -> Void) {
        let asked = currentGeneration
        queue.async {
            var result: UInt64?
            self.ifCurrent(asked) { result = self.currentSalt() }
            completion(result)
        }
    }

    func append(_ records: [NavRecord]) {
        let asked = currentGeneration
        queue.async {
            self.ifCurrent(asked) {
                self.sampleStore().append(rows: records.flatMap(NavJournal.encode))
            }
        }
    }

    func appendHashing(host: String, url: String, previous: String?, opener: String?, time: TimeInterval,
                       offset: Int, how: NavHow, completion: @escaping @Sendable (NavRecord?) -> Void) {
        let asked = currentGeneration
        queue.async {
            var made: NavRecord?
            self.ifCurrent(asked) {
                let salt = self.currentSalt()
                let record = NavRecord(time: time, utcOffset: offset, host: PredictHash.key(.host, host, salt: salt),
                                    url: PredictHash.key(.url, url, salt: salt),
                                    previousHost: previous.map { PredictHash.key(.host, $0, salt: salt) } ?? 0,
                                    opener: opener.map { PredictHash.key(.host, $0, salt: salt) } ?? 0, how: how)
                self.sampleStore().append(rows: NavJournal.encode(record))
                made = record
            }
            completion(made)
        }
    }

    func seed(_ visits: [NavImportedVisit]) {
        let asked = currentGeneration
        queue.async {
            self.ifCurrent(asked) {
                let store = self.sampleStore()
                let existing = NavJournal.decodeAll(store.readAll())
                let first = existing.map(\.time).min() ?? .infinity
                let salt = self.currentSalt()
                let room = max(0, NavJournal.capacity - existing.count)
                var records: [NavRecord] = []
                var previous: UInt64 = 0, previousTime: TimeInterval = -.infinity
                for visit in visits.sorted(by: { $0.time < $1.time }) where visit.time < first {
                    let host = PredictHash.key(.host, visit.bareHost, salt: salt)
                    // The previous visit within 30 minutes stands in for the tab's previous page.
                    let before = visit.time - previousTime < 1_800 ? previous : 0
                    records.append(NavRecord(time: visit.time.rounded(.down), utcOffset: visit.utcOffset, host: host,
                                          url: PredictHash.key(.url, visit.urlText, salt: salt),
                                          previousHost: before, opener: 0, how: visit.how, imported: true))
                    previous = host
                    previousTime = visit.time
                }
                store.append(rows: records.suffix(room).flatMap(NavJournal.encode))
            }
        }
    }

    func readAll(_ completion: @escaping @Sendable ([NavRecord]) -> Void) {
        let asked = currentGeneration
        queue.async {
            var records: [NavRecord] = []
            self.ifCurrent(asked) { records = NavJournal.decodeAll(self.sampleStore().readAll()) }
            completion(records)
        }
    }
}

