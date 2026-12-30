import Foundation

/// Bookmarks as a tree, like Safari: the root folder ("Bookmarks") holds the Favorites
/// folder (the start page's favorites, always first) and any other bookmarks and
/// folders. One binary plist, small enough to keep in memory; read on first use (or
/// preloaded off the main thread after launch), writes coalesced and off-main.
@MainActor
final class BookmarkStore {
    static let shared = BookmarkStore(file: BrowserData.isUnitTestRun ? nil
                                      : BrowserData.directory.appendingPathComponent("Bookmarks.plist"))

    final class Node: Codable {
        var id: UUID
        var title: String
        var url: URL?            // nil → folder
        var children: [Node]?
        var added: Date

        init(id: UUID = UUID(), title: String, url: URL?, children: [Node]? = nil, added: Date = Date()) {
            self.id = id
            self.title = title
            self.url = url
            self.children = children
            self.added = added
        }

        var isFolder: Bool { url == nil }
        /// Bookmarks inside this folder, at any depth.
        var bookmarkCount: Int { children?.reduce(0) { $0 + ($1.isFolder ? $1.bookmarkCount : 1) } ?? 0 }
    }

    /// The file's layout (versioned for later changes).
    private struct Stored: Codable {
        var version = 1
        var root: Node
    }

    static let favoritesID = UUID(uuidString: "00000000-0000-0000-0000-0000000000FA")!

    private let file: PlistFile<Stored>
    private var loadedRoot: Node?
    private var urlIndex: Set<String> = []
    private lazy var saver = SaveScheduler { [weak self] in self?.save() }

    init(file: URL?) {
        self.file = PlistFile(url: file, label: "kite.bookmarks")
    }

    /// Starts reading the file off the main thread (the first access then costs nothing).
    func preload() { if loadedRoot == nil { file.preload() } }

    var root: Node {
        if let loadedRoot { return loadedRoot }
        let root = file.read()?.root ?? Node(title: "Bookmarks", url: nil, children: [])
        if root.children?.first(where: { $0.id == Self.favoritesID }) == nil {
            root.children = [Node(id: Self.favoritesID, title: "Favorites", url: nil, children: [])] + (root.children ?? [])
        }
        loadedRoot = root
        reindex()
        return root
    }

    var favorites: Node { root.children!.first { $0.id == Self.favoritesID }! }

    func isFavorites(_ node: Node) -> Bool { node.id == Self.favoritesID }

    // MARK: Lookup

    /// The identity of a URL for "is it bookmarked": no trailing slash, no fragment.
    nonisolated static func key(_ url: URL) -> String {
        var text = url.absoluteString
        if let hash = text.firstIndex(of: "#") { text = String(text[..<hash]) }
        if text.hasSuffix("/") { text.removeLast() }
        return text
    }

    func isBookmarked(_ url: URL?) -> Bool {
        guard let url else { return false }
        _ = root
        return urlIndex.contains(Self.key(url))
    }

    /// The first bookmark of `url` (depth first, Favorites first).
    func node(for url: URL) -> Node? {
        let key = Self.key(url)
        return all().first { $0.url.map(Self.key) == key }
    }

    func isFavorite(_ url: URL) -> Bool {
        let key = Self.key(url)
        return favorites.children?.contains { $0.url.map(Self.key) == key } ?? false
    }

    /// Every bookmark (not folders), depth first.
    func all() -> [Node] {
        var result: [Node] = []
        func walk(_ node: Node) {
            if node.isFolder { node.children?.forEach(walk) } else { result.append(node) }
        }
        walk(root)
        return result
    }

    /// Every folder with its depth (for the folder picker), root first.
    func folders() -> [(node: Node, depth: Int)] {
        var result: [(Node, Int)] = []
        func walk(_ node: Node, _ depth: Int) {
            guard node.isFolder else { return }
            result.append((node, depth))
            node.children?.forEach { walk($0, depth + 1) }
        }
        walk(root, 0)
        return result
    }

    /// Bookmarks whose title or URL contains `text` (library search, suggestions: called on
    /// the main thread for every keystroke in the address field).
    func search(_ text: String, limit: Int = .max) -> [Node] {
        let needle = text.lowercased()
        guard !needle.isEmpty else { return [] }
        var result: [Node] = []
        for entry in searchIndex where result.count < limit {
            if entry.title.contains(needle) || entry.address.contains(needle) { result.append(entry.node) }
        }
        return result
    }

    /// `search`'s haystack: every bookmark with its lowercased title and displayed address, made
    /// on the first search after a change (before, each keystroke parsed and lowercased every
    /// bookmark's URL again).
    private var searchIndex: [(node: Node, title: String, address: String)] {
        if let builtSearchIndex { return builtSearchIndex }
        let made = all().map { node in (node, node.title.lowercased(), node.url.map { URLText.display($0).lowercased() } ?? "") }
        builtSearchIndex = made
        return made
    }
    private var builtSearchIndex: [(node: Node, title: String, address: String)]?

    /// The folder holding `node` and its index there.
    func location(of node: Node) -> (parent: Node, index: Int)? {
        func search(_ parent: Node) -> (Node, Int)? {
            if let index = parent.children?.firstIndex(where: { $0 === node }) { return (parent, index) }
            for child in parent.children ?? [] where child.isFolder {
                if let found = search(child) { return found }
            }
            return nil
        }
        return search(root)
    }

    /// Whether `node` is `folder` or contains it (a folder can't move into itself).
    func contains(_ node: Node, _ folder: Node) -> Bool {
        if node === folder { return true }
        return node.children?.contains { contains($0, folder) } ?? false
    }

    // MARK: Changes

    /// javascript: bookmarklets are never stored.
    static func isAllowed(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        return !scheme.isEmpty && scheme != "javascript" && scheme != "vbscript" && scheme != "data"
    }

    @discardableResult
    func add(url: URL, title: String, to folder: Node? = nil) -> Node? {
        guard Self.isAllowed(url) else { return nil }
        let target = folder ?? root
        // Already in this folder: nothing new (Safari allows duplicates elsewhere).
        if let existing = target.children?.first(where: { $0.url.map(Self.key) == Self.key(url) }) { return existing }
        let node = Node(title: title.isEmpty ? (url.host ?? url.absoluteString) : title, url: url)
        target.children = (target.children ?? []) + [node]
        changed()
        return node
    }

    @discardableResult
    func addFolder(title: String, to folder: Node? = nil) -> Node {
        let target = folder ?? root
        let node = Node(title: title.isEmpty ? "Untitled Folder" : title, url: nil, children: [])
        target.children = (target.children ?? []) + [node]
        changed()
        return node
    }

    /// Removes a bookmark or folder (with its contents). Root and Favorites stay.
    func remove(_ node: Node) {
        guard node !== root, !isFavorites(node), let place = location(of: node) else { return }
        place.parent.children?.remove(at: place.index)
        changed()
    }

    /// Removes every bookmark of `url` (the page menu's "Remove Bookmark").
    func remove(url: URL) {
        let key = Self.key(url)
        for node in all() where node.url.map(Self.key) == key { remove(node) }
    }

    func update(_ node: Node, title: String, url: URL?) {
        node.title = title.isEmpty ? (node.isFolder ? "Untitled Folder" : (url?.host ?? node.title)) : title
        if !node.isFolder, let url, Self.isAllowed(url) { node.url = url }
        changed()
    }

    /// Moves `node` into `folder` at `index` (an index in the folder before the move).
    func move(_ node: Node, to folder: Node, index: Int) {
        guard folder.isFolder, node !== root, !(isFavorites(node) && folder !== root), !contains(node, folder),
              let old = location(of: node) else { return }
        var index = index
        if old.parent === folder, old.index < index { index -= 1 }
        old.parent.children?.remove(at: old.index)
        var children = folder.children ?? []
        children.insert(node, at: max(0, min(index, children.count)))
        folder.children = children
        changed()
    }

    // MARK: Netscape bookmark files (Safari, Chrome, Firefox, Brave export this)

    /// Imports into a new "Imported" folder; returns the number of bookmarks.
    @discardableResult
    func importHTML(_ html: String, folderTitle: String = "Imported") -> Int {
        let folder = Node(title: folderTitle, url: nil, children: [])
        var count = 0
        var stack = [folder]
        for piece in html.components(separatedBy: "<") {
            let lower = piece.lowercased()
            if lower.hasPrefix("h3") {
                let title = piece.components(separatedBy: ">").dropFirst().first ?? "Folder"
                let child = Node(title: Self.unescape(title.trimmingCharacters(in: .whitespacesAndNewlines)), url: nil, children: [])
                stack.last?.children?.append(child)
                stack.append(child)
            } else if lower.hasPrefix("/dl") {
                if stack.count > 1 { stack.removeLast() }
            } else if lower.hasPrefix("a "), let range = piece.range(of: "href=\"", options: .caseInsensitive) {
                let rest = piece[range.upperBound...]
                guard let end = rest.firstIndex(of: "\""), let url = URL(string: Self.unescape(String(rest[..<end]))),
                      Self.isAllowed(url) else { continue }
                var added = Date()
                if let dateRange = piece.range(of: "add_date=\"", options: .caseInsensitive),
                   let close = piece[dateRange.upperBound...].firstIndex(of: "\""),
                   let seconds = Double(piece[dateRange.upperBound..<close]), seconds > 0 {
                    // Chrome writes microseconds since 1601 in some versions; seconds since 1970 otherwise.
                    added = Date(timeIntervalSince1970: seconds > 1e11 ? seconds / 1_000_000 - 11_644_473_600 : seconds)
                }
                let title = piece.components(separatedBy: ">").dropFirst().first ?? ""
                stack.last?.children?.append(Node(title: Self.unescape(title.trimmingCharacters(in: .whitespacesAndNewlines)), url: url, added: added))
                count += 1
            }
        }
        if count > 0 {
            root.children = (root.children ?? []) + [folder]
            changed()
        }
        return count
    }

    func exportHTML() -> String {
        var out = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <!-- This is an automatically generated file. It will be read and overwritten. DO NOT EDIT! -->
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>

        """
        func walk(_ node: Node, _ depth: Int) {
            let pad = String(repeating: "    ", count: depth)
            let date = Int(node.added.timeIntervalSince1970)
            if node.isFolder {
                let bar = isFavorites(node) ? " PERSONAL_TOOLBAR_FOLDER=\"true\"" : ""
                out += "\(pad)<DT><H3 ADD_DATE=\"\(date)\"\(bar)>\(Self.escape(node.title))</H3>\n\(pad)<DL><p>\n"
                node.children?.forEach { walk($0, depth + 1) }
                out += "\(pad)</DL><p>\n"
            } else if let url = node.url {
                out += "\(pad)<DT><A HREF=\"\(Self.escape(url.absoluteString))\" ADD_DATE=\"\(date)\">\(Self.escape(node.title))</A>\n"
            }
        }
        root.children?.forEach { walk($0, 1) }
        return out + "</DL><p>\n"
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    // MARK: Saving

    private func reindex() {
        urlIndex = Set(all().compactMap { $0.url.map(Self.key) })
        builtSearchIndex = nil
    }

    private func changed() {
        reindex()
        saver.schedule()
        BrowserData.changed()
    }

    private func save() {
        guard let loadedRoot else { return }
        file.write(Stored(root: loadedRoot))
    }

    /// Writes now and waits (tests, and before the app is suspended).
    func flush() {
        saver.flush()
        file.flush()
    }
}
