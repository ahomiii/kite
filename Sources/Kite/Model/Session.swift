import AppKit
import CryptoKit
import os

/// A page's back/forward list as WebKit saves it (`WKWebView.interactionState`). Live and sleeping
/// tabs, closed tabs, undo entries and closed windows all hold one, tens of KB each (a real session of
/// 2.0 MB compresses to 110 KB), so a few seconds after it was made it is kept compressed, all of its
/// holders sharing the one object. Coded as the plain bytes: the session file's form is unchanged.
final class TabState: Codable, Equatable, Sendable {
    private enum Content {
        case plain(Data)
        case packed(Data, count: Int)
    }
    private let content: OSAllocatedUnfairLock<Content>
    private let digestLock = OSAllocatedUnfairLock<Data?>(uncheckedState: nil)
    /// What the session file gets (`saved`): found out once per state, on the session's queue.
    private enum Saved { case unknown, same, cleaned(TabState), nothing }
    private let savedForm = OSAllocatedUnfairLock<Saved>(uncheckedState: .unknown)

    init(_ data: Data) {
        content = OSAllocatedUnfairLock(uncheckedState: .plain(data))
        if data.count >= Self.smallest { Self.packLater(self) }
    }

    convenience init?(_ interactionState: Any?) {
        guard let data = interactionState as? Data else { return nil }
        self.init(data)
    }

    /// What `WKWebView.interactionState` takes.
    var data: Data {
        switch content.withLockUnchecked({ $0 }) {
        case .plain(let data): return data
        case .packed(let data, let count): return Self.unpack(data, count: count) ?? Data()
        }
    }

    /// This state without the sign-ins (`user:password@`) of its pages' addresses: itself when there
    /// are none, nil when one can't be taken out. Off the main thread: reads the whole state, once.
    var saved: TabState? {
        switch savedForm.withLockUnchecked({ $0 }) {
        case .same: return self
        case .cleaned(let state): return state
        case .nothing: return nil
        case .unknown: break
        }
        let data = data
        guard let cleaned = SavedStateCleaner.clean(data) else {
            savedForm.withLockUnchecked { $0 = .nothing }
            return nil
        }
        guard cleaned != data else {
            savedForm.withLockUnchecked { $0 = .same }
            return self
        }
        let state = TabState(cleaned)
        savedForm.withLockUnchecked { $0 = .cleaned(state) }
        return state
    }

    /// The bytes it takes in memory now (self-tests).
    var storedBytes: Int {
        switch content.withLockUnchecked({ $0 }) {
        case .plain(let data), .packed(let data, _): return data.count
        }
    }

    convenience init(from decoder: Decoder) throws { self.init(try decoder.singleValueContainer().decode(Data.self)) }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(data)
    }
    static func == (a: TabState, b: TabState) -> Bool { a === b || a.data == b.data }

    // MARK: Compressing

    private static let smallest = 2048
    private struct Waiting: @unchecked Sendable { weak var state: TabState? }
    private static let queue = DispatchQueue(label: "kite.tabstate", qos: .utility)
    /// Made since the last round (one round for all of them, so a restored session costs one).
    private static let waiting = OSAllocatedUnfairLock(initialState: [Waiting]())
    static let packSeconds: TimeInterval = 5

    /// Never on the main thread, and not at once: many are replaced by the page's next save, and a launch has other work.
    private static func packLater(_ state: TabState) {
        let first = waiting.withLock { list in
            list.append(Waiting(state: state))
            return list.count == 1
        }
        if first { queue.asyncAfter(deadline: .now() + packSeconds) { packAll() } }
    }

    private static func packAll() {
        let round = waiting.withLock { list in
            defer { list = [] }
            return list
        }
        for item in round { autoreleasepool { item.state?.pack() } }
    }

    static func packNowForTesting() { queue.sync { packAll() } }

    /// SHA-256 of the uncompressed state bytes, cached so session saves detect changes
    /// without decompressing every packed TabState on every 10 s timer tick.
    var contentDigest: Data {
        if let cached = digestLock.withLockUnchecked({ $0 }) { return cached }
        let raw: Data
        switch content.withLockUnchecked({ $0 }) {
        case .plain(let data): raw = data
        case .packed(let data, let count): raw = Self.unpack(data, count: count) ?? Data()
        }
        let hash = Data(SHA256.hash(data: raw))
        digestLock.withLockUnchecked { $0 = hash }
        return hash
    }

    private func pack() {
        guard case .plain(let data) = content.withLockUnchecked({ $0 }),
              let packed = try? (data as NSData).compressed(using: .lzfse) as Data, packed.count < data.count / 2 else { return }
        guard Self.unpack(packed, count: data.count) == data else { return }
        if digestLock.withLockUnchecked({ $0 == nil }) {
            let hash = Data(SHA256.hash(data: data))
            digestLock.withLockUnchecked { $0 = hash }
        }
        content.withLockUnchecked { $0 = .packed(packed, count: data.count) }
    }

    private static func unpack(_ packed: Data, count: Int) -> Data? {
        guard let data = try? (packed as NSData).decompressed(using: .lzfse) as Data, data.count == count else { return nil }
        return data
    }
}

struct TabRecord: Codable {
    var id: UUID
    var kind: Tab.Kind
    var url: URL?
    var homeURL: URL?
    var title: String
    /// WKWebView.interactionState (back/forward list).
    var state: TabState?
    /// Last time the tab was viewed (Arc's auto-archive).
    var lastActive: Date?
    /// Arc: the pinned-tab folder this tab is in (nil = top level; optional for old sessions).
    var folderID: UUID? = nil
    /// Brave tab group (TabGroups.swift); nil when ungrouped.
    var groupID: UUID? = nil
    /// Recent visits (Tab.visits, decayed when saved); nil for old sessions.
    var visits: Double? = nil
    var bgeSmallV1: Data? = nil
    /// Tab.searchDescription; nil for old sessions.
    var searchDescription: String? = nil
    /// Tab.customTitle (the user's name for the tab); nil when it has none.
    var customTitle: String? = nil

    /// As saved: without sign-ins in addresses.
    mutating func removeSignIns() {
        if let url, url.hasSignIn { self.url = url.withoutSignIn }
        if let homeURL, homeURL.hasSignIn { self.homeURL = homeURL.withoutSignIn }
        if let state, case let saved = state.saved, saved !== state { self.state = saved }
    }
}

/// Arc: a folder in a space's Pinned section.
struct FolderRecord: Codable {
    var id: UUID
    var name: String
    var collapsed: Bool
    /// Number of top-level pinned tabs above the folder.
    var position: Int
}

struct SpaceRecord: Codable {
    var id: UUID
    var name: String
    var icon: String
    var theme: SpaceTheme
    var pinned: [TabRecord]
    var tabs: [TabRecord]
    var selected: UUID?
    var folders: [FolderRecord]? = nil
    /// `SpaceColor` raw value (nil: gray; a name this build doesn't know reads as gray).
    var color: String? = nil
    /// The space's own favorites (Separate favorites for each space); nil: none yet.
    var favorites: [TabRecord]? = nil
}

struct WindowRecord: Codable {
    var favorites: [TabRecord]
    var spaces: [SpaceRecord]
    var currentSpace: Int
    var frame: String?
    /// Brave tab groups of the window (nil in older sessions).
    var groups: [TabGroupRecord]? = nil
    /// Split views of the window (UI/Shared/SplitLayout.swift); nil when none.
    var splits: [SplitRecord]? = nil
}

struct SessionRecord: Codable {
    var version = 1
    var windows: [WindowRecord]

    /// As saved: without sign-ins in addresses.
    mutating func removeSignIns() {
        func clean(_ tabs: inout [TabRecord]) { for index in tabs.indices { tabs[index].removeSignIns() } }
        for window in windows.indices {
            clean(&windows[window].favorites)
            for space in windows[window].spaces.indices {
                clean(&windows[window].spaces[space].pinned)
                clean(&windows[window].spaces[space].tabs)
                if windows[window].spaces[space].favorites != nil { clean(&windows[window].spaces[space].favorites!) }
            }
        }
    }
}

extension SessionRecord {
    var withoutVisits: SessionRecord {
        func clear(_ tabs: inout [TabRecord]) { for i in tabs.indices { tabs[i].visits = nil } }
        var copy = self
        for w in copy.windows.indices {
            clear(&copy.windows[w].favorites)
            for s in copy.windows[w].spaces.indices {
                clear(&copy.windows[w].spaces[s].pinned)
                clear(&copy.windows[w].spaces[s].tabs)
                if copy.windows[w].spaces[s].favorites != nil { clear(&copy.windows[w].spaces[s].favorites!) }
            }
        }
        return copy
    }
    /// Incremental SHA-256 over the session's fields using each TabState's cached digest,
    /// avoiding full PropertyList encoding and LZFSE decompression just to detect changes.
    func contentDigest(includeVisits: Bool) -> Data {
        var hasher = SHA256()
        func feed(_ value: Int) { var v = value.littleEndian; withUnsafeBytes(of: &v) { hasher.update(bufferPointer: $0) } }
        func feed(_ value: Double?) {
            if let value { feed(1); var b = value.bitPattern.littleEndian; withUnsafeBytes(of: &b) { hasher.update(bufferPointer: $0) } }
            else { feed(0) }
        }
        func feed(_ string: String?) {
            if let string { feed(string.utf8.count); hasher.update(data: Data(string.utf8)) } else { feed(-1) }
        }
        func feed(_ uuid: UUID?) {
            if let uuid { feed(1); withUnsafeBytes(of: uuid.uuid) { hasher.update(bufferPointer: $0) } } else { feed(0) }
        }
        func feedTabs(_ tabs: [TabRecord]) {
            feed(tabs.count)
            for tab in tabs {
                feed(tab.id)
                feed(tab.kind.rawValue)
                feed(tab.url?.absoluteString)
                feed(tab.homeURL?.absoluteString)
                feed(tab.title)
                if let state = tab.state { feed(1); hasher.update(data: state.contentDigest) } else { feed(0) }
                feed(tab.lastActive?.timeIntervalSinceReferenceDate)
                feed(tab.folderID)
                feed(tab.groupID)
                if includeVisits { feed(tab.visits) }
                if let vec = tab.bgeSmallV1 { feed(vec.count); hasher.update(data: vec) } else { feed(-1) }
                feed(tab.searchDescription)
                feed(tab.customTitle)
            }
        }
        feed(version)
        feed(windows.count)
        for window in windows {
            feedTabs(window.favorites)
            feed(window.spaces.count)
            for space in window.spaces {
                feed(space.id)
                feed(space.name)
                feed(space.icon)
                feed(space.theme.primary)
                feed(space.theme.secondary)
                feedTabs(space.pinned)
                feedTabs(space.tabs)
                feed(space.color)
                if let favorites = space.favorites { feed(1); feedTabs(favorites) } else { feed(0) }
                feed(space.selected)
                if let folders = space.folders {
                    feed(folders.count)
                    for folder in folders {
                        feed(folder.id); feed(folder.name); feed(folder.collapsed ? 1 : 0); feed(folder.position)
                    }
                } else { feed(-1) }
            }
            feed(window.currentSpace)
            feed(window.frame)
            if let groups = window.groups {
                feed(groups.count)
                for group in groups {
                    feed(group.id); feed(group.title); feed(group.color.rawValue); feed(group.collapsed ? 1 : 0)
                    feed(group.surface?.rawValue); feed(group.icon)
                }
            } else { feed(-1) }
            if let splits = window.splits {
                func feedNode(_ node: SplitNodeRecord) {
                    feed(node.tab); feed(node.axis); feed(node.size)
                    feed(node.children?.count ?? -1)
                    node.children?.forEach(feedNode)
                }
                feed(splits.count)
                for split in splits { feed(split.layout); feedNode(split.root) }
            } else { feed(-1) }
        }
        return Data(hasher.finalize())
    }
}

extension WindowRecord {
    /// Every tab of the window (favorites, pinned and open tabs of all spaces).
    var allTabs: [TabRecord] { favorites + spaces.flatMap { ($0.favorites ?? []) + $0.pinned + $0.tabs } }

    /// The tabs the window shows when it opens: its favorites and the current space's.
    var shownTabs: [TabRecord] {
        guard spaces.indices.contains(currentSpace) else { return favorites }
        return favorites + spaces[currentSpace].pinned + spaces[currentSpace].tabs
    }
}

/// Saves open windows to one compressed file, coalesced so a burst of changes costs one
/// write, off the main thread (docs/performance.md, "Session file").
///
/// Files in the profile's support folder:
/// - `Session.kses`: the session. "KSZ1", the plist's length (UInt32, little-endian), then the
///   binary plist compressed with LZFSE (`SessionFile`): a 2 MB session is ~110 KB on disk.
///   Rewritten 10 s after a change, and only when its content differs from the last write.
/// - `Session.plist`: the uncompressed binary plist an older Kite reads and writes. Kite writes
///   it only at a clean quit, an update relaunch or when the last window closes (a mirror,
///   marked with the `mirrorAttribute` extended attribute), so a downgrade still finds the
///   session. Read only when it is the newer one: an older build wrote it after Kite last did
///   (no mark, modified after `Session.kses`), or it is the only file (the first launch after
///   the update).
/// - `Last Session.kses` or `Last Session.plist`: the previous run's session, a copy of the file
///   it was read from (see `preserveLastSession`).
/// Both forms are recognised by their content (`SessionFile.decode`), whatever the file name.
@MainActor
final class SessionStore {
    static let shared = SessionStore()
    private var pending = false
    private let queue = DispatchQueue(label: "kite.session", qos: .utility)
    /// Runs on `queue` only.
    private let writer = Writer()
    var windowsProvider: (() -> [WindowRecord])?

    nonisolated static var fileURL: URL { AppPaths.support.appendingPathComponent("Session.kses") }
    /// What Kite wrote before the compressed file, and what an older Kite reads.
    nonisolated static var legacyURL: URL { AppPaths.support.appendingPathComponent("Session.plist") }
    /// Set on the `Session.plist` this Kite writes next to `Session.kses`: an older build's
    /// write (atomic, a new file) drops it.
    nonisolated static let mirrorAttribute = "com.arturberkovics.kite.session-mirror"

    /// `setNeedsSave` calls (self-tests).
    private(set) var saveRequests = 0

    func setNeedsSave() {
        saveRequests += 1
        guard !pending else { return }
        pending = true
        // Generous delay: a page load changes often.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            self?.pending = false
            self?.saveNow(sync: false)
        }
    }

    /// `sync`: quitting, relaunching for an update, or the last window closing. These also
    /// refresh the uncompressed `Session.plist` for an older Kite.
    func saveNow(sync: Bool) {
        preloaded = nil
        // Quitting (or the last window closing): each live page's back/forward list as WebKit has it now,
        // with the scroll position it reached, not the copy cached at its last navigation (`Tab.record`).
        Tab.recordsLiveState = sync
        defer { Tab.recordsLiveState = false }
        // With no normal window open (the last one was just closed, or only private
        // windows are left) the saved session stays as it was: like Brave, the next
        // launch reopens the last window instead of an empty session.
        guard let windows = windowsProvider?(), !windows.isEmpty else { return }
        let record = SessionRecord(windows: windows)
        let writer = writer, url = Self.fileURL, legacy = Self.legacyURL
        let write: @Sendable () -> Void = { writer.write(record, to: url, legacy: legacy, mirror: sync) }
        if sync { queue.sync(execute: write) } else { queue.async(execute: write) }
    }

    /// Writes made and skipped (self-tests).
    var writesForTesting: (written: Int, skipped: Int) { queue.sync { (writer.written, writer.skipped) } }

    /// The encoder side, confined to `queue`.
    private final class Writer: @unchecked Sendable {
        /// SHA-256 of the content last written to each file (nil: not written by this run).
        private var lastDigest: Data?
        private var lastLegacyDigest: Data?
        /// An unmarked Session.plist (the update's, or an older build's after a downgrade) was
        /// marked as superseded by this run's Session.kses.
        private var legacySuperseded = false
        private(set) var written = 0
        private(set) var skipped = 0

        /// `mirror`: also refresh the uncompressed `legacy` file for an older Kite.
        func write(_ record: SessionRecord, to url: URL, legacy: URL, mirror: Bool) {
            autoreleasepool {
                var record = record
                record.removeSignIns()
                // A tab's `visits` decay all the time: alone they are no change worth a write, or every
                // save would be one (they go out with the next real change, and at quit).
                let digest = record.contentDigest(includeVisits: mirror)
                let needsPrimary = digest != lastDigest || !FileManager.default.fileExists(atPath: url.path)
                let needsLegacy = mirror && (digest != lastLegacyDigest || !FileManager.default.fileExists(atPath: legacy.path))
                guard needsPrimary || needsLegacy else {
                    skipped += 1
                    return
                }
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                guard let plist = try? encoder.encode(record) else { return }
                if !needsPrimary {
                    skipped += 1
                } else if let data = SessionFile.compressed(plist), (try? data.write(to: url, options: .atomic)) != nil {
                    lastDigest = digest
                    written += 1
                    // Session.kses now holds the session: a Session.plist left from before (older
                    // content) must not look newer to the next launch.
                    if !legacySuperseded {
                        legacySuperseded = true
                        if FileManager.default.fileExists(atPath: legacy.path), !SessionFile.hasMirrorMark(legacy) {
                            SessionFile.setMirrorMark(legacy)
                        }
                    }
                }
                guard needsLegacy else { return }
                guard (try? plist.write(to: legacy, options: .atomic)) != nil else { return }
                SessionFile.setMirrorMark(legacy)
                lastLegacyDigest = digest
            }
        }
    }

    /// The session read by `preserveLastSession`, handed to the `load()` that follows it (one
    /// decode at launch instead of two). Dropped by any save.
    private var preloaded: SessionRecord?

    func load() -> SessionRecord? {
        if let preloaded {
            self.preloaded = nil
            return preloaded
        }
        for url in Self.sources() {
            if let session = Self.read(url) { return session }
        }
        return nil
    }

    /// The session files to try, best first: the newer of the two forms, then the other.
    nonisolated static func sources() -> [URL] {
        let fm = FileManager.default, compressed = fileURL, legacy = legacyURL
        let hasCompressed = fm.fileExists(atPath: compressed.path), hasLegacy = fm.fileExists(atPath: legacy.path)
        switch (hasCompressed, hasLegacy) {
        case (false, false): return []
        case (true, false): return [compressed]
        case (false, true): return [legacy]
        case (true, true):
            // An unmarked Session.plist modified after Session.kses: an older Kite ran since.
            let modified = { (url: URL) in (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast }
            let legacyNewer = !SessionFile.hasMirrorMark(legacy) && modified(legacy) > modified(compressed)
            return legacyNewer ? [legacy, compressed] : [compressed, legacy]
        }
    }

    nonisolated static func read(_ url: URL) -> SessionRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SessionFile.decode(data)
    }

    // MARK: Prefetch

    /// Reading, decompressing and decoding the session costs the main thread ~1.5 ms for 20 tabs,
    /// 5 ms for 100 and 8 ms for 300 (a launch's first decode) before the first window can be
    /// made. `main` starts it on another core while AppKit starts up (like `BookmarkStore.prefetch`);
    /// `preserveLastSession` takes the result. It only reads: this process doesn't hold the
    /// profile's instance lock yet.
    private struct Prefetched: @unchecked Sendable {   // handed over once, from the reading queue to the main thread
        let stamps: [FileStamp?]
        let url: URL
        let session: SessionRecord
    }
    private static var pending: LaunchRead<Prefetched>?

    static func prefetch() {
        pending = LaunchRead {
            let stamps = sourceStamps()
            guard let url = sources().first, let session = read(url) else { return nil }
            // The icons of the tabs the first window shows, while that window isn't there yet.
            let off = Bench.enabled && ProcessInfo.processInfo.environment["KITE_BENCH_ICONS"] == "0"
            if LaunchWarmup.restoresSession, !off {
                let shown = session.windows.flatMap(\.shownTabs).compactMap { $0.url ?? $0.homeURL }
                DispatchQueue.global(qos: .userInitiated).async { FaviconStore.readAhead(shown) }
            }
            return Prefetched(stamps: stamps, url: url, session: session)
        }
    }

    /// The prefetched session, if the files are still the ones it was read from: a Kite that was
    /// quitting meanwhile may have saved since (the files are then read again, as without a prefetch).
    private static func takePrefetched() -> Prefetched? {
        defer { pending = nil }
        guard let loaded = pending?.take(), loaded.stamps == sourceStamps() else { return nil }
        return loaded
    }

    nonisolated private static func sourceStamps() -> [FileStamp?] { [FileStamp(fileURL), FileStamp(legacyURL)] }

    // MARK: Last session

    /// The previous run's windows, copied aside at launch before anything saves over the
    /// session file: History ▸ Reopen All Windows from Last Session (and the restore bar)
    /// bring them back even when the launch didn't, e.g. with "Open my last tabs" off, or
    /// windows closed since. Kept in the form it was read in: `Last Session.kses`, or
    /// `Last Session.plist` when the session came from `Session.plist`; the other is removed.
    static var lastSessionURL: URL { AppPaths.support.appendingPathComponent("Last Session.kses") }
    static var legacyLastSessionURL: URL { AppPaths.support.appendingPathComponent("Last Session.plist") }
    private var preserved = false

    /// The Last Session file there is (the compressed one first).
    private static var currentLastSessionURL: URL? {
        [lastSessionURL, legacyLastSessionURL].first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Once per run, before the first save. A session file that can't be read (a damaged
    /// file, a newer format) is moved aside instead of being overwritten, and the other form
    /// (if any) is tried.
    func preserveLastSession() {
        guard !preserved else { return }
        preserved = true
        let fm = FileManager.default
        let prefetched = Self.takePrefetched()
        for url in Self.sources() {
            guard let session = prefetched?.url == url ? prefetched?.session : Self.read(url) else {
                AppPaths.setAsideUnreadable(url)
                continue
            }
            preloaded = session
            guard session.windows.contains(where: { !$0.allTabs.isEmpty }) else { return }
            let legacy = url == Self.legacyURL
            let last = legacy ? Self.legacyLastSessionURL : Self.lastSessionURL
            let staged = AppPaths.support.appendingPathComponent(".Last Session-\(UUID().uuidString).\(url.pathExtension)")
            do {
                try fm.copyItem(at: url, to: staged)
                // rename(2) replaces it in one step too; `replaceItemAt` took 2 ms of every launch.
                guard rename(staged.path, last.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
                try? fm.removeItem(at: legacy ? Self.lastSessionURL : Self.legacyLastSessionURL)
                // The copy holds what was just decoded: the restore bar's check at launch
                // (`lastSessionTabIDs`) needn't decode it again.
                if let stamp = FileStamp(last) { lastSessionIDs = (last, stamp, session.windows.map { $0.allTabs.map(\.id) }) }
            } catch {
                try? fm.removeItem(at: staged)
            }
            return
        }
    }

    func loadLastSession() -> SessionRecord? { Self.currentLastSessionURL.flatMap(Self.read) }

    /// Each window's tab ids in the Last Session file, decoded again only when the file changes:
    /// the History and app menus ask on every open (`AppDelegate.lastSessionTabCount`), and the
    /// file holds every tab's back/forward list (megabytes for a large session), which was
    /// decoded on the main thread each time.
    private var lastSessionIDs: (url: URL, stamp: FileStamp, windows: [[UUID]])?

    func lastSessionTabIDs() -> [[UUID]] {
        guard let url = Self.currentLastSessionURL, let stamp = FileStamp(url) else {
            lastSessionIDs = nil
            return []
        }
        if let cached = lastSessionIDs, cached.url == url, cached.stamp == stamp { return cached.windows }
        let windows = Self.read(url)?.windows.map { $0.allTabs.map(\.id) } ?? []
        lastSessionIDs = (url, stamp, windows)
        return windows
    }
}

/// The session file's two forms: the compressed one ("KSZ1", UInt32 little-endian plist
/// length, LZFSE of the binary plist) and a bare binary plist (what Kite wrote before, and
/// still writes for an older Kite: `SessionStore`).
enum SessionFile {
    static let magic = Data("KSZ1".utf8)
    /// A decoded plist larger than this is not a session (a damaged length).
    static let maxPlistBytes = 1 << 30

    static func compressed(_ plist: Data) -> Data? {
        guard plist.count <= maxPlistBytes, let body = try? (plist as NSData).compressed(using: .lzfse) else { return nil }
        var out = magic
        withUnsafeBytes(of: UInt32(plist.count).littleEndian) { out.append(contentsOf: $0) }
        out.append(body as Data)
        return out
    }

    /// The plist inside `data`: decompressed when it starts with the magic, else `data` as is.
    /// Nil for a compressed file that doesn't decompress to its stated length.
    static func plist(_ data: Data) -> Data? {
        guard data.starts(with: magic) else { return data }
        guard data.count > 8 else { return nil }
        let length = data.subdata(in: data.startIndex + 4 ..< data.startIndex + 8)
            .withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard length > 0, length <= maxPlistBytes,
              let plist = try? (data.subdata(in: data.startIndex + 8 ..< data.endIndex) as NSData).decompressed(using: .lzfse),
              plist.length == length else { return nil }
        return plist as Data
    }

    static func decode(_ data: Data) -> SessionRecord? {
        guard let plist = plist(data) else { return nil }
        return try? PropertyListDecoder().decode(SessionRecord.self, from: plist)
    }

    static func setMirrorMark(_ url: URL) {
        _ = url.withUnsafeFileSystemRepresentation { path in
            path.map { setxattr($0, SessionStore.mirrorAttribute, "1", 1, 0, XATTR_NOFOLLOW) } ?? -1
        }
    }

    static func hasMirrorMark(_ url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in
            path.map { getxattr($0, SessionStore.mirrorAttribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0 } ?? false
        }
    }
}

/// Which version of a file is on disk: an atomic write makes a new file (inode), any other
/// change to it or its extended attributes a new change time.
private struct FileStamp: Equatable {
    private let device: dev_t, inode: ino_t, size: off_t
    private let modified: Int, modifiedNanos: Int, changed: Int, changedNanos: Int

    /// Nil when there is no such file.
    init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }
}

enum AppPaths {
    /// Moves a file of the profile that exists but can't be used (damaged, or written by a newer build)
    /// aside as "Name (unreadable <time>).ext": the next save would otherwise replace it. Nothing to do
    /// when there is no such file. `companions`: suffixes of files that belong to it (SQLite's "-wal",
    /// "-shm"). False when it could not be moved.
    @discardableResult
    static func setAsideUnreadable(_ url: URL, companions: [String] = []) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return true }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let folder = url.deletingLastPathComponent(), name = url.deletingPathExtension().lastPathComponent
        var aside = folder.appendingPathComponent("\(name) (unreadable \(stamp)).\(url.pathExtension)")
        if fm.fileExists(atPath: aside.path) {   // a second one within the same second
            aside = folder.appendingPathComponent("\(name) (unreadable \(stamp) \(UUID().uuidString.prefix(4))).\(url.pathExtension)")
        }
        guard (try? fm.moveItem(at: url, to: aside)) != nil else { return false }
        for suffix in companions where fm.fileExists(atPath: url.path + suffix) {
            try? fm.moveItem(atPath: url.path + suffix, toPath: aside.path + suffix)
        }
        return true
    }

    /// The app's bundled resource folder `name` (Blocker, Pages). A debug binary run on its own
    /// (`.build/debug/Kite`, not inside Kite.app) has no Contents/Resources: it then uses the
    /// source tree's `Resources/<name>`, so the ad blocker and Kite's pages work as in the app
    /// (before, the blocker started with no rules and its self-tests failed). Release: the bundle only.
    static func bundledResource(_ name: String) -> URL? {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent(name, isDirectory: true)
        #if DEBUG
        if let bundled, FileManager.default.fileExists(atPath: bundled.path) { return bundled }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()   // Sources/Kite/Model
            .appendingPathComponent("../../../Resources/\(name)", isDirectory: true).standardizedFileURL
        if FileManager.default.fileExists(atPath: source.path) { return source }
        #endif
        return bundled
    }

    /// `-KiteDataDir <dir>` (launch argument) or `KITE_PROFILE_DIR=<dir>` replaces both
    /// folders with <dir>/Support and <dir>/Caches (benchmarks, tests, clean profiles).
    private static let profileOverride = (LaunchArguments.string("KiteDataDir")
        ?? ProcessInfo.processInfo.environment["KITE_PROFILE_DIR"])
        .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }

    /// A `-KiteDataDir` / `KITE_PROFILE_DIR` override is in effect (tests, benchmarks).
    static var isOverridden: Bool { profileOverride != nil }
    /// The `-KiteDataDir` / `KITE_PROFILE_DIR` folder, when one is in effect.
    static var overrideFolder: URL? { profileOverride }

    /// Where downloads (and agent PDFs without a path) go: ~/Downloads. A `-KiteDataDir`
    /// run (tests) uses <dir>/Downloads: it never writes to the user's Downloads, nor
    /// needs macOS's permission for it (a pending prompt would hang an unattended run).
    static let downloads: URL = {
        // The same override as `support` (also `KITE_PROFILE_DIR`: bench runs never write to ~/Downloads).
        guard let dir = profileOverride else {
            return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        }
        let url = dir.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static let support: URL = {
        // Bench override, else the profile's folder (default profile: ~/Library/Application Support/Kite).
        let url = profileOverride?.appendingPathComponent("Support", isDirectory: true) ?? ProfileContext.supportDirectory
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        makePrivate(url)
        return url
    }()

    /// History, session, bookmarks and the agent token are for this user only (0700),
    /// also when the folder isn't under ~/Library (a `-KiteDataDir` in /tmp).
    private static func makePrivate(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 != 0 else { return }
        chmod(url.path, 0o700)
    }

    static let caches: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = profileOverride?.appendingPathComponent("Caches", isDirectory: true)
            ?? base.appendingPathComponent(AppInfo.name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        makePrivate(url)
        return url
    }()
}

enum AppInfo {
    static let name = (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? "Kite"
}
