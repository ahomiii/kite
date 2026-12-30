import AppKit

/// Bookmarks as a tree (bar / other folders), stored as one binary plist.
/// Small enough to keep fully in memory; writes are coalesced and off-main.
@MainActor
final class BookmarkStore {
    static let shared = BookmarkStore()

    final class Node: Codable {
        var id: UUID
        var title: String
        var url: URL?            // nil → folder
        var children: [Node]?
        var added: Date

        init(title: String, url: URL?, children: [Node]? = nil) {
            id = UUID()
            self.title = title
            self.url = url
            self.children = children
            added = Date()
        }

        var isFolder: Bool { url == nil }
    }

    struct Root: Codable {
        var bar: Node
        var other: Node
    }

    /// The tree as values, to encode off the main thread: encoding 1,000 bookmarks takes several
    /// milliseconds, copying them well under one. The same keys as `Node` and `Root`.
    private struct Snapshot: Encodable, Sendable {
        struct Item: Encodable, Sendable {
            let id: UUID
            let title: String
            let url: URL?
            let children: [Item]?
            let added: Date

            @MainActor
            init(_ node: Node) {
                id = node.id
                title = node.title
                url = node.url
                children = node.children?.map(Item.init)
                added = node.added
            }
        }
        let bar, other: Item

        @MainActor
        init(_ root: Root) {
            bar = Item(root.bar)
            other = Item(root.other)
        }

        func write(to url: URL) {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            guard let data = try? encoder.encode(self) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    private(set) var root: Root
    /// Called after any change. Prefer `observe(_:_:)`, which drops the handler once
    /// its owner is gone.
    var onChange: [() -> Void] = []
    private let observers = ObserverList()

    /// Calls `handler` after every change while `owner` is alive (capture it weakly).
    func observe(_ owner: AnyObject, _ handler: @escaping () -> Void) { observers.add(owner, handler) }

    /// javascript: bookmarklets are never stored: clicked from Kite's own pages they
    /// would run with the kite:// bridge.
    static func isAllowed(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        return !scheme.isEmpty && scheme != "javascript" && scheme != "vbscript"
    }
    private var savePending = false
    private let saveQueue = DispatchQueue(label: "kite.bookmarks", qos: .utility)
    private var urlIndex: Set<String> = []

    nonisolated private static var fileURL: URL { AppPaths.support.appendingPathComponent("Bookmarks.plist") }

    private init() {
        if let loaded = Prefetch.take() {
            root = loaded.root
            urlIndex = loaded.urlIndex
        } else {
            // A file that exists but can't be read (damaged, or written by a newer
            // build) is moved aside, as SessionStore does: the next save would
            // otherwise replace every bookmark with this empty tree.
            AppPaths.setAsideUnreadable(Self.fileURL)
            root = Root(bar: Node(title: "Bookmarks Bar", url: nil, children: []),
                        other: Node(title: "Other Bookmarks", url: nil, children: []))
            reindex()
        }
    }

    /// Reading and decoding Bookmarks.plist (and indexing its URLs) costs ~7 µs per bookmark:
    /// 7 ms for 1,000 imported bookmarks, 35 ms for 5,000. The Horizontal layout's chrome
    /// (bookmarks bar, star button) and the main menu need the store before the first window
    /// can be drawn, so `main` starts the read on another core (`prefetch`) while AppKit
    /// starts up, and `init` takes the result: the same tree, read from the same file, at
    /// most waiting for the read to finish. Without a prefetch (or a second store, which
    /// never happens) `init` reads the file itself, as before.
    @MainActor private enum Prefetch {
        struct Loaded: @unchecked Sendable {   // handed over once, from the reading queue to the main thread
            let root: Root
            let urlIndex: Set<String>
        }
        static var pending: LaunchRead<Loaded>?

        static func start() { pending = LaunchRead { read() } }

        static func take() -> Loaded? {
            guard let pending else { return read() }
            self.pending = nil
            return pending.take()
        }

        nonisolated private static func read() -> Loaded? {
            guard let data = try? Data(contentsOf: BookmarkStore.fileURL),
                  let root = try? PropertyListDecoder().decode(Root.self, from: data) else { return nil }
            return Loaded(root: root, urlIndex: Set(urls(in: root).map(BookmarkStore.key)))
        }
    }

    /// `main`: starts reading the bookmarks on another core (see `Prefetch`).
    static func prefetch() { Prefetch.start() }

    var bar: Node { root.bar }
    var other: Node { root.other }

    func isBookmarked(_ url: URL?) -> Bool {
        guard let url else { return false }
        return urlIndex.contains(Self.key(url)) || url.hasSignIn && urlIndex.contains(Self.key(url.withoutSignIn))
    }

    func node(for url: URL) -> Node? {
        let key = Self.key(url)
        let node = all().first { $0.url.map(Self.key) == key }
        return node == nil && url.hasSignIn ? self.node(for: url.withoutSignIn) : node
    }

    /// Every bookmark (not folders), depth first.
    func all() -> [Node] { Self.bookmarks(in: root) }

    nonisolated private static func bookmarks(in root: Root) -> [Node] {
        var result: [Node] = []
        func walk(_ node: Node) {
            if node.isFolder { node.children?.forEach(walk) } else { result.append(node) }
        }
        walk(root.bar)
        walk(root.other)
        return result
    }

    nonisolated private static func urls(in root: Root) -> [URL] { bookmarks(in: root).compactMap(\.url) }

    func add(url: URL, title: String, to folder: Node? = nil) {
        guard Self.isAllowed(url), !isBookmarked(url) else { return }
        let target = folder ?? root.bar
        let node = Node(title: title.isEmpty ? (url.host ?? url.absoluteString) : title, url: url)
        target.children = (target.children ?? []) + [node]
        changed()
        registerUndo("Add Bookmark", node, at: (target, (target.children?.count ?? 1) - 1), adding: true)
    }

    func addFolder(title: String, to folder: Node? = nil) {
        let target = folder ?? root.bar
        let node = Node(title: title, url: nil, children: [])
        target.children = (target.children ?? []) + [node]
        changed()
        registerUndo("Add Folder", node, at: (target, (target.children?.count ?? 1) - 1), adding: true)
    }

    func remove(_ node: Node) {
        let place = location(of: node)
        func walk(_ parent: Node) {
            parent.children?.removeAll { $0 === node }
            parent.children?.forEach(walk)
        }
        walk(root.bar)
        walk(root.other)
        changed()
        if let place { registerUndo(node.isFolder ? "Delete Folder" : "Delete Bookmark", node, at: place, adding: false) }
    }

    // MARK: Undo (Edit ▸ Undo Delete Bookmark…, from the window it was done in)

    /// The folder holding `node` and its index there.
    private func location(of node: Node) -> (parent: Node, index: Int)? {
        func search(_ parent: Node) -> (Node, Int)? {
            if let index = parent.children?.firstIndex(where: { $0 === node }) { return (parent, index) }
            for child in parent.children ?? [] where child.isFolder {
                if let found = search(child) { return found }
            }
            return nil
        }
        return search(root.bar) ?? search(root.other)
    }

    /// Puts `node` (with its subtree) exactly at `index` of `parent`.
    private func place(_ node: Node, in parent: Node, at index: Int) {
        func detach(_ folder: Node) {
            folder.children?.removeAll { $0 === node }
            folder.children?.forEach(detach)
        }
        detach(root.bar)
        detach(root.other)
        var children = parent.children ?? []
        children.insert(node, at: max(0, min(index, children.count)))
        parent.children = children
        changed()
    }

    /// An add (undo removes it) or a delete (undo puts it back where it was).
    private func registerUndo(_ name: String, _ node: Node, at place: (parent: Node, index: Int), adding: Bool) {
        let restore: () -> Void = { [weak self] in self?.place(node, in: place.parent, at: place.index) }
        let delete: () -> Void = { [weak self] in self?.remove(node) }
        UndoCenter.shared.registerGlobal(name, undo: adding ? delete : restore, redo: adding ? restore : delete)
    }

    func remove(url: URL) {
        if let node = node(for: url) { remove(node) }
    }

    func rename(_ node: Node, title: String, url: URL?) {
        let old = (title: node.title, url: node.url)
        node.title = title
        if !node.isFolder, let url, Self.isAllowed(url) { node.url = url }
        changed()
        // (Importers call this unchanged, just to save and notify.)
        if old.title != node.title || old.url != node.url {
            let new = (title: node.title, url: node.url)
            UndoCenter.shared.registerGlobal(node.isFolder ? "Rename Folder" : "Edit Bookmark",
                undo: { [weak self] in self?.rename(node, title: old.title, url: old.url) },
                redo: { [weak self] in self?.rename(node, title: new.title, url: new.url) })
        }
    }

    private func isDescendant(_ candidate: Node, of ancestor: Node) -> Bool {
        for child in ancestor.children ?? [] {
            if child === candidate || (child.isFolder && isDescendant(candidate, of: child)) { return true }
        }
        return false
    }

    /// Moves `node` into `folder` at `index`.
    func move(_ node: Node, to folder: Node, index: Int) {
        guard folder !== node, !isDescendant(folder, of: node) else { return }
        let old = location(of: node)
        defer {
            if let old, let new = location(of: node), old.parent !== new.parent || old.index != new.index {
                UndoCenter.shared.registerGlobal(node.isFolder ? "Move Folder" : "Move Bookmark",
                    undo: { [weak self] in self?.place(node, in: old.parent, at: old.index) },
                    redo: { [weak self] in self?.place(node, in: new.parent, at: new.index) })
            }
        }
        var index = index
        if let current = folder.children?.firstIndex(where: { $0 === node }), current < index { index -= 1 }
        func detach(_ parent: Node) {
            parent.children?.removeAll { $0 === node }
            parent.children?.forEach(detach)
        }
        detach(root.bar)
        detach(root.other)
        var children = folder.children ?? []
        children.insert(node, at: max(0, min(index, children.count)))
        folder.children = children
        changed()
    }

    /// Imports a Netscape bookmark file (what Brave, Chrome, Safari and Arc export).
    func importHTML(_ html: String) -> Int {
        let folder = Node(title: "Imported", url: nil, children: [])
        var count = 0
        var stack = [folder]
        let scanner = html.components(separatedBy: "<")
        for piece in scanner {
            let lower = piece.lowercased()
            if lower.hasPrefix("h3") {
                let title = piece.components(separatedBy: ">").dropFirst().first ?? "Folder"
                let child = Node(title: Self.unescape(title), url: nil, children: [])
                stack.last?.children?.append(child)
                stack.append(child)
            } else if lower.hasPrefix("/dl") {
                if stack.count > 1 { stack.removeLast() }
            } else if lower.hasPrefix("a "), let range = piece.range(of: "href=\"", options: .caseInsensitive) {
                let rest = piece[range.upperBound...]
                guard let end = rest.firstIndex(of: "\""), let url = URL(string: Self.unescape(String(rest[..<end]))), Self.isAllowed(url) else { continue }   // `&amp;` in a query
                let title = piece.components(separatedBy: ">").dropFirst().first ?? ""
                stack.last?.children?.append(Node(title: Self.unescape(title), url: url))
                count += 1
            }
        }
        if count > 0 {
            root.other.children = (root.other.children ?? []) + [folder]
            changed()
        }
        return count
    }

    func exportHTML() -> String {
        var out = "<!DOCTYPE NETSCAPE-Bookmark-file-1>\n<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">\n<TITLE>Bookmarks</TITLE>\n<H1>Bookmarks</H1>\n<DL><p>\n"
        func walk(_ node: Node, _ depth: Int) {
            let pad = String(repeating: "    ", count: depth)
            if node.isFolder {
                out += "\(pad)<DT><H3>\(Self.escape(node.title))</H3>\n\(pad)<DL><p>\n"
                node.children?.forEach { walk($0, depth + 1) }
                out += "\(pad)</DL><p>\n"
            } else if let url = node.url {
                out += "\(pad)<DT><A HREF=\"\(Self.escape(url.absoluteString))\">\(Self.escape(node.title))</A>\n"
            }
        }
        walk(root.bar, 1)
        walk(root.other, 1)
        return out + "</DL><p>\n"
    }

    // MARK: Private

    nonisolated private static func key(_ url: URL) -> String {
        var text = url.absoluteString
        if text.hasSuffix("/") { text.removeLast() }
        return text
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private func reindex() {
        urlIndex = Set(Self.urls(in: root).map(Self.key))
    }

    private func changed() {
        reindex()
        onChange.forEach { $0() }
        observers.notify()
        guard !savePending else { return }
        savePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.savePending else { return }
            self.writeAsync()
        }
    }

    private func writeAsync() {
        savePending = false
        let snapshot = Snapshot(root), url = Self.fileURL
        saveQueue.async { snapshot.write(to: url) }
    }

    /// Writes any pending bookmark edits synchronously before quit or relaunch.
    func flushSync() {
        if savePending {
            writeAsync()
        }
        saveQueue.sync {}
    }
}

/// Per-site settings Brave keeps: shields, zoom level.
@MainActor
final class SiteSettings {
    static let shared = SiteSettings()
    private let defaults = UserDefaults.standard

    /// Zoom levels chosen in private windows: kept in memory only (a private page's
    /// host is never written to the settings) and forgotten with the last private window.
    private var privateZoom: [String: Double] = [:]

    func forgetPrivate() { privateZoom = [:] }

    /// Brave remembers page zoom per host.
    func zoom(for host: String?, isPrivate: Bool = false) -> CGFloat {
        guard let host else { return 1 }
        if isPrivate, let value = privateZoom[host] { return CGFloat(value) }
        let value = (defaults.dictionary(forKey: "siteZoom") as? [String: Double])?[host] ?? 1
        return CGFloat(value)
    }

    func setZoom(_ zoom: CGFloat, for host: String?, isPrivate: Bool = false) {
        guard let host else { return }
        if isPrivate { privateZoom[host] = Double(zoom); return }
        var all = (defaults.dictionary(forKey: "siteZoom") as? [String: Double]) ?? [:]
        if abs(zoom - 1) < 0.01 { all[host] = nil } else { all[host] = Double(zoom) }
        defaults.set(all, forKey: "siteZoom")
    }
}
