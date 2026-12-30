import Foundation

/// Readers for WebKit browsers with files of their own: Orion (Kagi) and DuckDuckGo.
/// Safari and Safari Technology Preview use the Safari readers. Like every reader, these
/// only read (copies of databases, property lists in memory), off the main thread.
extension BrowserImport {
    // MARK: Orion

    /// `favourites.plist`: every item by its id, `{id, parentId, title, type: "folder" | "bookmark", url, index}`.
    /// Top-level folders named like a favorites bar become the bar; other folders are kept as folders.
    static func readOrionBookmarks(_ profile: URL) throws -> Bookmarks {
        var result = Bookmarks()
        if let data = try readIfPresent(profile.appendingPathComponent("favourites.plist")) {
            result = try parseOrionBookmarks(data)
        }
        if let data = try readIfPresent(profile.appendingPathComponent("reading_list.plist")) {
            result.readingList = parseOrionReadingList(data)
        }
        return result
    }

    static func parseOrionBookmarks(_ data: Data) throws -> Bookmarks {
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw Failure.unreadable
        }
        struct Entry { var id: String; var parent: String?; var title: String; var folder: Bool; var url: String?; var index: Int }
        let entries = plist.compactMap { key, value -> Entry? in
            guard let item = value as? [String: Any] else { return nil }
            let type = item["type"] as? String ?? ""
            guard type == "folder" || type == "bookmark" else { return nil }
            return Entry(id: item["id"] as? String ?? key, parent: item["parentId"] as? String, title: item["title"] as? String ?? "",
                         folder: type == "folder", url: item["url"] as? String, index: (item["index"] as? NSNumber)?.intValue ?? 0)
        }
        let ids = Set(entries.map(\.id))
        func order(_ list: [Entry]) -> [Entry] { list.sorted { ($0.index, $0.id) < ($1.index, $1.id) } }
        let children = Dictionary(grouping: entries.filter { $0.parent.map(ids.contains) == true }, by: { $0.parent ?? "" })
            .mapValues(order)
        func items(_ id: String, depth: Int) -> [Item] {
            guard depth < maxFolderDepth else { return [] }
            return (children[id] ?? []).compactMap { item($0, depth: depth) }
        }
        func item(_ entry: Entry, depth: Int) -> Item? {
            if entry.folder { return .folder(Folder(title: entry.title.isEmpty ? "Folder" : entry.title, children: items(entry.id, depth: depth + 1))) }
            guard let text = entry.url, let url = URL(string: text), isAllowedURL(url) else { return nil }
            return .link(title: entry.title, url: url)
        }
        var result = Bookmarks()
        var loose: [Item] = []
        func place(_ entry: Entry) {
            guard entry.folder else { if let link = item(entry, depth: 1) { loose.append(link) }; return }
            let name = entry.title.lowercased()
            if ["favorites", "favourites", "favorites bar", "favourites bar", "bookmarks bar"].contains(name) {
                result.bar += items(entry.id, depth: 1)
            } else if entry.title.isEmpty || name == "bookmarks" {
                // Orion's managed root (and its "Bookmarks" folder): what's inside is placed the same way.
                for child in children[entry.id] ?? [] where child.id != entry.id { place(child) }
            } else if case .folder(let folder)? = item(entry, depth: 1), !folder.children.isEmpty {
                result.others.append(folder)
            }
        }
        // Every item's parent chain ends at a root, so this can't loop.
        for root in order(entries.filter { $0.parent.map(ids.contains) != true }) { place(root) }
        if !loose.isEmpty { result.others.insert(Folder(title: "Bookmarks", children: loose), at: 0) }
        return result
    }

    /// `reading_list.plist`: a list of `{title, url}`, the URL as a string or as `{relative: …}` (an archived NSURL).
    static func parseOrionReadingList(_ data: Data) -> [(URL, String)] {
        guard let list = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            let text = entry["url"] as? String ?? (entry["url"] as? [String: Any])?["relative"] as? String
            guard let text, let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            return (url, entry["title"] as? String ?? "")
        }
    }

    /// Orion's `history`: `history_items` (URL, TITLE, VISIT_COUNT, LAST_VISIT_TIME) and `visits`.
    /// Depending on the version, times are text ("2026-12-01 10:11:12", UTC) or seconds
    /// since 2001; older files have no per-item count or time, only the visits table.
    static func streamOrionHistory(_ file: URL, batch: Int, _ body: ([Visit]) -> Void) throws {
        let db = try ImportDB(copyOf: file)
        try stream(db, orionHistorySQL(db), batch: batch, body)
    }

    static func orionHistorySQL(_ db: ImportDB) -> String {
        let columns = Set(db.columns("history_items").map { $0.lowercased() })
        func unix(_ value: String) -> String {
            """
            CASE WHEN typeof(\(value)) IN ('integer', 'real')
                 THEN CASE WHEN \(value) > 1500000000 THEN \(value) ELSE \(value) + 978307200 END
                 ELSE CAST(strftime('%s', \(value)) AS REAL) END
            """
        }
        if columns.contains("last_visit_time") {
            let count = columns.contains("visit_count") ? "IFNULL(visit_count, 1)" : "1"
            return """
                SELECT url, IFNULL(title, ''), \(count), \(unix("last_visit_time")) AS t FROM history_items
                ORDER BY t DESC LIMIT 100000
                """
        }
        return """
            SELECT h.url, IFNULL(h.title, ''), COUNT(*), \(unix("MAX(v.visit_time)")) AS t FROM history_items h
            JOIN visits v ON v.history_item_id = h.id GROUP BY h.id ORDER BY t DESC LIMIT 100000
            """
    }

    // MARK: DuckDuckGo

    /// `Bookmarks.sqlite` (Core Data, plain text): BookmarkEntity rows under the "bookmarks_root"
    /// folder, which DuckDuckGo's bookmarks bar shows. Favorites are bookmarks there too.
    static func readDuckDuckGoBookmarks(_ file: URL) throws -> Bookmarks {
        let db = try ImportDB(copyOf: file)
        let columns = Set(db.columns("ZBOOKMARKENTITY").map { $0.uppercased() })
        guard columns.isSuperset(of: ["Z_PK", "ZPARENT", "ZUUID", "ZTITLE", "ZURL", "ZISFOLDER"]) else { throw Failure.unreadable }
        // Core Data keeps an ordered relationship's order in Z_FOK_<relationship>.
        let order = columns.contains("Z_FOK_PARENT") ? "Z_FOK_PARENT, Z_PK" : "Z_PK"
        var filters = ["1"]
        if columns.contains("ZISPENDINGDELETION") { filters.append("IFNULL(ZISPENDINGDELETION, 0) = 0") }
        if columns.contains("ZISSTUB") { filters.append("IFNULL(ZISSTUB, 0) = 0") }
        struct Row { var id: Int64; var parent: Int64?; var uuid: String; var title: String; var url: String; var folder: Bool }
        var rows: [Row] = []
        try db.each("""
            SELECT Z_PK, ZPARENT, IFNULL(ZUUID, ''), IFNULL(ZTITLE, ''), IFNULL(ZURL, ''), IFNULL(ZISFOLDER, 0)
            FROM ZBOOKMARKENTITY WHERE \(filters.joined(separator: " AND ")) ORDER BY \(order)
            """) { row in
            rows.append(Row(id: row.int(0), parent: row.isNull(1) ? nil : row.int(1), uuid: row.text(2), title: row.text(3),
                            url: row.text(4), folder: row.int(5) != 0))
            return true
        }
        let children = Dictionary(grouping: rows.filter { $0.parent != nil }, by: { $0.parent! })
        func items(_ parent: Int64, depth: Int = 0) -> [Item] {
            guard depth < maxFolderDepth else { return [] }
            return (children[parent] ?? []).compactMap { row in
                if row.folder { return .folder(Folder(title: row.title, children: items(row.id, depth: depth + 1))) }
                guard let url = URL(string: row.url), isAllowedURL(url) else { return nil }
                return .link(title: row.title, url: url)
            }
        }
        var result = Bookmarks()
        if let root = rows.first(where: { $0.uuid == "bookmarks_root" }) { result.bar = items(root.id) }
        return result
    }
}
