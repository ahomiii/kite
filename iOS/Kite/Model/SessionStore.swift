import CryptoKit
import UIKit

/// Saves and restores each window's tabs (normal tabs only: private tabs are never
/// written to disk), with their tab groups, pinned state and mute, and which group is
/// on screen. One binary plist per scene in Application Support/Sessions, encoded and
/// written off the main thread, at most one write per second (a burst of title/URL changes is
/// one write), and not at all when the content is what the file already holds. Restored tabs
/// are records: no web view until shown.
///
/// Not compressed (unlike the Mac's `Session.kses`): measured in the Simulator, an iOS tab's
/// interaction state is ~3.7 KB with five back items, a 12-tab window 47 KB (LZFSE: 9 KB) and
/// its atomic write 0.3–0.4 ms either way, so compression would buy little and cost the file's
/// readability by older builds.
@MainActor
final class SessionStore {
    static let shared = SessionStore()

    struct TabRecord: Codable {
        var id: UUID
        var url: URL?
        var title: String
        var state: Data?
        var lastActive: Date
        // Added in round two (older sessions have none: ungrouped, unpinned, unmuted).
        var group: UUID? = nil
        var pinned: Bool? = nil
        var muted: Bool? = nil
    }

    struct WindowRecord: Codable {
        var tabs: [TabRecord]
        /// The selected tab of the group on screen.
        var selected: UUID?
        var groups: [TabGroup]? = nil
        var currentGroup: UUID? = nil
        /// Each group's selected tab, by group id ("" for the ungrouped tabs).
        var selectedInGroups: [String: UUID]? = nil
    }

    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Sessions", isDirectory: true)
    }()

    private let queue = DispatchQueue(label: "kite.session", qos: .utility)
    private let writer = Writer()
    /// Each scene's scheduled save and when it runs.
    private var pending: [String: (work: DispatchWorkItem, deadline: DispatchTime)] = [:]
    /// Stores being restored (no saves of a half-built list).
    private var restoring: Set<String> = []

    private func file(for scene: String) -> URL {
        let safe = scene.replacingOccurrences(of: "/", with: "_")
        return Self.directory.appendingPathComponent(safe + ".plist")
    }

    /// A window was restored (or started empty) since launch: later new windows start empty.
    private var restoredAny = false

    /// The tabs of the scene. The app's first window after launch, when nothing is saved
    /// under its scene, takes the tabs of the most recently saved window that no open scene
    /// owns: iOS gives the window a new scene after the app was swiped away in the app
    /// switcher (or killed a few times in a row), and the tabs stay, as in Safari.
    func restore(into store: TabStore) {
        restoring.insert(store.sceneIdentifier)
        defer { restoring.remove(store.sceneIdentifier); restoredAny = true }
        let own = file(for: store.sceneIdentifier)
        var data: Data?
        if Preferences.shared.restoreTabs {
            data = try? Data(contentsOf: own)
            if data == nil, !restoredAny { data = adoptLeftover(as: own) }
        }
        guard let data, let record = try? PropertyListDecoder().decode(WindowRecord.self, from: data) else {
            store.restore(tabs: [], privateTabs: [], selected: nil, selectedPrivate: nil, isPrivate: false)
            return
        }
        restore(record, into: store)
        // Snapshots for the tab overview are read lazily (TabSnapshots).
    }

    /// The session files no open scene owns, most recently saved first.
    static func leftovers(in directory: URL, openScenes: Set<String>) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        func saved(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        return files.filter { $0.pathExtension == "plist" && !openScenes.contains($0.deletingPathExtension().lastPathComponent) }
            .sorted { saved($0) > saved($1) }
    }

    /// Moves the newest leftover session to `own` and returns it; older leftovers are deleted
    /// (windows closed long ago whose scene iOS dropped while the app was not running).
    private func adoptLeftover(as own: URL) -> Data? {
        let open = Set(UIApplication.shared.openSessions.map { file(for: $0.persistentIdentifier).deletingPathExtension().lastPathComponent })
        return Self.adoptLeftover(in: Self.directory, as: own, openScenes: open)
    }

    static func adoptLeftover(in directory: URL, as own: URL, openScenes: Set<String>) -> Data? {
        var adopted: Data?
        for url in leftovers(in: directory, openScenes: openScenes) {
            if adopted == nil, let data = try? Data(contentsOf: url),
               (try? PropertyListDecoder().decode(WindowRecord.self, from: data)) != nil {
                adopted = data
                try? FileManager.default.moveItem(at: url, to: own)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return adopted
    }

    private func restore(_ record: WindowRecord, into store: TabStore) {
        let tabs = record.tabs.map { item -> Tab in
            let tab = Tab(id: item.id, url: item.url, title: item.title, isPrivate: false)
            tab.interactionState = item.state
            tab.lastActive = item.lastActive
            tab.groupID = item.group
            tab.isPinned = item.pinned ?? false
            tab.restoreMuted(item.muted ?? false)
            return tab
        }
        var selectedInGroups: [UUID: UUID] = [:]
        for (key, value) in record.selectedInGroups ?? [:] {
            selectedInGroups[key.isEmpty ? TabStore.ungroupedKey : (UUID(uuidString: key) ?? TabStore.ungroupedKey)] = value
        }
        store.restore(tabs: tabs, privateTabs: [], selected: record.selected, selectedPrivate: nil, isPrivate: false,
                      groups: record.groups ?? [], currentGroup: record.currentGroup, selectedInGroups: selectedInGroups)
    }

    /// The delay of a save for a change of the selected tab's title (a page's ticking title
    /// is written at most this often; the Mac waits as long for every change).
    static let titleDelay: TimeInterval = 10

    /// Saves `store`'s window `delay` seconds from now (`now`: at once). A save already due
    /// sooner covers this change too; one due later is brought forward. (Every change used to
    /// push the save back by a second: a title changing faster than that postponed it until
    /// the window left the screen.)
    func save(_ store: TabStore, now: Bool = false, delay: TimeInterval = 1.0) {
        let scene = store.sceneIdentifier
        guard !restoring.contains(scene) else { return }
        let deadline = DispatchTime.now() + delay
        if !now, let scheduled = pending[scene], scheduled.deadline <= deadline { return }
        pending[scene]?.work.cancel()
        pending[scene] = nil
        let work = DispatchWorkItem { [weak self, weak store] in
            MainActor.assumeIsolated {
                guard let self, let store else { return }
                self.pending[scene] = nil
                self.write(store)
            }
        }
        if now {
            work.perform()
        } else {
            pending[scene] = (work, deadline)
            DispatchQueue.main.asyncAfter(deadline: deadline, execute: work)
        }
    }

    private func write(_ store: TabStore) {
        let record = Self.record(of: store)
        let url = file(for: store.sceneIdentifier)
        let writer = writer
        queue.async { writer.write(record, to: url) }
    }

    /// Encodes and writes the files, on `queue` only.
    private final class Writer: @unchecked Sendable {
        /// SHA-256 of the plist last written to each file (encoding the same record twice gives
        /// the same bytes).
        private var written: [URL: SHA256.Digest] = [:]
        private(set) var writes = 0
        private(set) var skipped = 0

        func write(_ record: WindowRecord, to url: URL) {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            guard let data = try? encoder.encode(record) else { return }
            let digest = SHA256.hash(data: data)
            if written[url] == digest, FileManager.default.fileExists(atPath: url.path) {
                skipped += 1
                return
            }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil {
                written[url] = digest
                writes += 1
            } else {
                written[url] = nil
            }
        }

        func forget(_ url: URL) { written[url] = nil }
    }

    /// What is written for a window (tests read it).
    static func record(of store: TabStore) -> WindowRecord {
        let selection = store.selectedIDsForSession
        var selectedInGroups: [String: UUID] = [:]
        for (key, value) in selection.byGroup {
            selectedInGroups[key == TabStore.ungroupedKey ? "" : key.uuidString] = value
        }
        return WindowRecord(
            tabs: store.tabs.map { tab in
                TabRecord(id: tab.id, url: tab.url, title: tab.title,
                          state: (tab.webView?.interactionState as? Data) ?? tab.interactionState,
                          lastActive: tab.lastActive, group: tab.groupID,
                          pinned: tab.isPinned ? true : nil, muted: tab.isMuted ? true : nil)
            },
            selected: selection.current,
            groups: store.groups.isEmpty ? nil : store.groups,
            currentGroup: store.currentGroupID,
            selectedInGroups: selectedInGroups.isEmpty ? nil : selectedInGroups)
    }

    /// Restores a record into a store (tests; `restore(into:)` reads it from disk).
    func apply(_ record: WindowRecord, to store: TabStore) {
        restoring.insert(store.sceneIdentifier)
        defer { restoring.remove(store.sceneIdentifier) }
        restore(record, into: store)
    }

    /// iOS dropped a window's scene. Its tabs go when another open window keeps saved tabs (a
    /// window closed on iPad) or tabs are not restored anyway. Otherwise they stay for the
    /// next window: the app's only window was swiped away in the app switcher.
    func discard(sceneIdentifier: String) {
        let url = file(for: sceneIdentifier)
        let others = UIApplication.shared.openSessions.filter { $0.persistentIdentifier != sceneIdentifier }
        let kept = others.contains { FileManager.default.fileExists(atPath: file(for: $0.persistentIdentifier).path) }
        guard kept || !Preferences.shared.restoreTabs else { return }
        let writer = writer
        queue.async {
            writer.forget(url)
            try? FileManager.default.removeItem(at: url)
        }
    }

    #if DEBUG
    /// Tests: the scene's session file.
    func fileForTesting(_ scene: String) -> URL { file(for: scene) }
    /// Tests: a save is scheduled for the scene.
    func isSavePendingForTesting(_ scene: String) -> Bool { pending[scene] != nil }
    /// Tests: cancels the scene's scheduled save.
    func cancelSaveForTesting(_ scene: String) {
        pending[scene]?.work.cancel()
        pending[scene] = nil
    }
    /// Tests: waits for the writes queued so far; files written and writes skipped since launch.
    func drainForTesting() -> (writes: Int, skipped: Int) {
        queue.sync { (writer.writes, writer.skipped) }
    }
    #endif
}
