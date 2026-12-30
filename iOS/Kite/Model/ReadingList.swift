import Foundation

/// Safari's Reading List: pages saved for later, newest first, unread / read. One
/// small binary plist, read on first use (or preloaded off the main thread after
/// launch); writes coalesced and off-main. Ported from the Mac app's ReadingList.
@MainActor
final class ReadingList {
    static let shared = ReadingList(file: BrowserData.isUnitTestRun ? nil
                                    : BrowserData.directory.appendingPathComponent("ReadingList.plist"))

    struct Item: Codable, Equatable, Hashable {
        var id = UUID()
        var url: URL
        var title: String
        var added = Date()
        var read = false
        /// When it was marked read (sorting the "read" part, newest first).
        var readDate: Date?
    }

    private let file: PlistFile<[Item]>
    private var loaded: [Item]?
    private lazy var saver = SaveScheduler { [weak self] in self?.save() }

    init(file: URL?) {
        self.file = PlistFile(url: file, label: "kite.readinglist")
    }

    func preload() { if loaded == nil { file.preload() } }

    /// Newest first.
    private(set) var items: [Item] {
        get {
            if let loaded { return loaded }
            let items = file.read() ?? []
            loaded = items
            return items
        }
        set {
            loaded = newValue
            saver.schedule()
            BrowserData.changed()
        }
    }

    var unread: [Item] { items.filter { !$0.read } }
    var readItems: [Item] { items.filter(\.read) }
    /// Unread first (newest first), then read ones.
    var sortedItems: [Item] { unread + readItems }

    func contains(_ url: URL?) -> Bool {
        guard let url else { return false }
        let key = BookmarkStore.key(url)
        return items.contains { BookmarkStore.key($0.url) == key }
    }

    /// Adds a page (or moves it back to the top, unread, when it's already there).
    func add(url: URL, title: String) {
        guard url.scheme == "http" || url.scheme == "https" else { return }
        var list = items
        let key = BookmarkStore.key(url)
        if let index = list.firstIndex(where: { BookmarkStore.key($0.url) == key }) {
            var item = list.remove(at: index)
            item.read = false
            item.readDate = nil
            item.added = Date()
            if !title.isEmpty { item.title = title }
            list.insert(item, at: 0)
        } else {
            list.insert(Item(url: url, title: title.isEmpty ? URLText.host(url) : title), at: 0)
        }
        items = list
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
    }

    func removeAll(read: Bool) {
        items.removeAll { $0.read == read }
    }

    func setRead(_ id: UUID, _ read: Bool) {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].read != read else { return }
        var list = items
        list[index].read = read
        list[index].readDate = read ? Date() : nil
        items = list
    }

    /// Opening an item from the list marks it read (Safari).
    func markRead(url: URL) {
        let key = BookmarkStore.key(url)
        if let item = items.first(where: { BookmarkStore.key($0.url) == key && !$0.read }) { setRead(item.id, true) }
    }

    func item(_ id: UUID) -> Item? { items.first { $0.id == id } }

    private func save() {
        guard let loaded else { return }
        file.write(loaded)
    }

    func flush() {
        saver.flush()
        file.flush()
    }
}
