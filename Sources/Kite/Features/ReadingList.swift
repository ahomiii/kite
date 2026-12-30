import AppKit

/// Brave's reading list: pages saved for later, unread first. One small binary
/// plist per profile (ReadingList.plist), loaded on first use; writes are
/// coalesced and off the main thread.
@MainActor
final class ReadingList {
    static let shared = ReadingList()

    struct Item: Codable, Equatable {
        var id = UUID()
        var url: URL
        var title: String
        var added = Date()
        var read = false
    }

    private(set) var items: [Item]
    var onChange: [() -> Void] = []
    private var savePending = false
    private let saveQueue = DispatchQueue(label: "kite.reading-list", qos: .utility)

    private static var fileURL: URL { AppPaths.support.appendingPathComponent("ReadingList.plist") }

    #if DEBUG
    /// Self-tests: a second list reading the same file, as the next launch would.
    static func reloadedForTesting() -> ReadingList { ReadingList() }
    #endif

    private init() {
        if let data = try? Data(contentsOf: Self.fileURL),
           let items = try? PropertyListDecoder().decode([Item].self, from: data) {
            self.items = items
        } else {
            // A damaged file is moved aside, as BookmarkStore does: the next save would
            // otherwise replace the whole list with this empty one.
            AppPaths.setAsideUnreadable(Self.fileURL)
            items = []
        }
    }

    var unread: [Item] { items.filter { !$0.read } }
    var readItems: [Item] { items.filter(\.read) }

    func contains(_ url: URL?) -> Bool {
        guard let url else { return false }
        let page = url.withoutSignIn
        return items.contains { $0.url == page }
    }

    func add(url: URL, title: String) {
        guard url.scheme == "http" || url.scheme == "https" else { NSSound.beep(); return }
        let url = url.withoutSignIn
        if let index = items.firstIndex(where: { $0.url == url }) {
            var item = items.remove(at: index)
            item.read = false
            item.added = Date()
            items.insert(item, at: 0)
        } else {
            items.insert(Item(url: url, title: title.isEmpty ? (url.host ?? url.absoluteString) : title), at: 0)
        }
        changed()
    }

    func remove(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items.remove(at: index)
        changed()
        UndoCenter.shared.registerGlobal("Remove from Reading List", undo: { [weak self] in
            guard let self, !self.items.contains(where: { $0.id == item.id }) else { return }
            self.items.insert(item, at: min(index, self.items.count))
            self.changed()
        }, redo: { [weak self] in self?.remove(item.id) })
    }

    func setRead(_ id: UUID, _ read: Bool) {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].read != read else { return }
        items[index].read = read
        changed()
    }

    private func changed() {
        onChange.forEach { $0() }
        guard !savePending else { return }
        savePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.savePending else { return }
            self.writeAsync()
        }
    }

    private func writeAsync() {
        savePending = false
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(items) else { return }
        let url = Self.fileURL
        saveQueue.async { try? data.write(to: url, options: .atomic) }
    }

    /// Writes any pending reading-list edits synchronously before quit or relaunch.
    func flushSync() {
        if savePending {
            savePending = false
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            if let data = try? encoder.encode(items) {
                let url = Self.fileURL
                saveQueue.sync { try? data.write(to: url, options: .atomic) }
                return
            }
        }
        saveQueue.sync {}
    }
}
