import Foundation
import CommonCrypto
import CryptoKit

/// Dia's sidebar: per profile, `tabs.db` holds its spaces, pinned tabs (with groups)
/// and favorites. The file is an encrypted SQLite database (SQLCipher-style pages:
/// AES-256-CBC, HMAC-SHA512, 80 reserved bytes per 4 KB page) whose key is derived
/// from the "Dia Safe Storage" key, the same one its passwords and cookies need.
/// Format as read by Ardia's open-source importer (crates/ardia-import-readers,
/// dia_sidebar.rs). Everything is decrypted in memory; the plain copy SQLite reads
/// sits in a private temporary folder that is deleted right after.
extension BrowserImport {
    static let diaSidebarFile = "tabs.db"

    /// Favorites and, per space, its pinned tabs (groups become folders), in Arc's shape so
    /// the same code brings them into Kite's spaces.
    static func readDiaSpaces(_ source: Source, key root: Data) throws -> ArcSidebar {
        let file = source.directory.appendingPathComponent(diaSidebarFile)
        let main = try readData(file)
        guard main.count <= DiaDatabase.maximumBytes else { throw Failure.message("Dia’s sidebar file is too large.") }
        var wal = try readIfPresent(URL(fileURLWithPath: file.path + "-wal"))
        if let size = wal?.count, size > DiaDatabase.maximumBytes { wal = nil }
        let label = "profile/\(source.directory.lastPathComponent)/tabs"
        let key = DiaDatabase.key(root: root, label: label)
        // Changes Dia hasn't checkpointed yet are in the WAL; if those pages don't verify, the main file alone.
        guard let plain = DiaDatabase.decrypt(main: main, wal: wal, key: key) ?? DiaDatabase.decrypt(main: main, wal: nil, key: key) else {
            throw Failure.message("Dia’s sidebar couldn’t be decrypted.")
        }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("KiteImport-\(UUID().uuidString)", isDirectory: true)
        let copy = folder.appendingPathComponent(diaSidebarFile)
        let db: ImportDB
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try plain.write(to: copy)
            db = try ImportDB(owning: copy)
        } catch {
            try? fm.removeItem(at: folder)
            throw Failure.unreadable
        }
        let fallback = source.profile == "Default" ? source.browser : source.profile
        return try parseDiaSidebar(db, untitledSpace: fallback)
    }

    /// The decrypted database: `nodes` (a tree of windows, pinned containers, favorites,
    /// groups, tabs and their content panes), `tab_groups`, `content_panes` + `web_contents`
    /// (each pane's page) and `spaces`.
    static func parseDiaSidebar(_ db: ImportDB, untitledSpace: String) throws -> ArcSidebar {
        let tables = Set(["nodes", "tab_groups", "content_panes", "web_contents", "spaces"].filter { !db.columns($0).isEmpty })
        guard tables.contains("nodes") else { throw Failure.message("Dia’s sidebar file has no tabs.") }
        struct Node { var id: Int64; var kind: String; var space: String }
        var roots: [Node] = []
        var children: [Int64: [Node]] = [:]
        var nodeOfEntity: [String: Int64] = [:]
        var seen = Set<Int64>()
        try db.each("""
            SELECT id, kind, entity_id, parent_id, space_id FROM nodes WHERE deleted_at IS NULL ORDER BY "order", id
            """) { row in
            guard let id = row.int("id"), let kind = row.text("kind"), seen.insert(id).inserted else { return true }
            if let entity = row.text("entity_id") { nodeOfEntity["\(kind):\(entity)"] = id }
            let node = Node(id: id, kind: kind, space: row.text("space_id") ?? "")
            if let parent = row.int("parent_id") { children[parent, default: []].append(node) } else { roots.append(node) }
            return true
        }
        func node(_ row: ImportDB.Row, kind: String) -> Int64? {
            row.int("node_id") ?? row.text("id").flatMap { nodeOfEntity["\(kind):\($0)"] }
        }
        var groups: [Int64: String] = [:]
        if tables.contains("tab_groups") {
            try db.each("SELECT * FROM tab_groups") { row in
                if let id = node(row, kind: "group") { groups[id] = row.text("title") ?? "" }
                return true
            }
        }
        // A pane's page; with several pages per pane (its history), the newest row wins.
        var panes: [Int64: (title: String, url: URL)] = [:]
        if tables.contains("content_panes"), tables.contains("web_contents") {
            try db.each("""
                SELECT p.*, w.url AS page_url, w.title AS page_title FROM content_panes p
                JOIN web_contents w ON w.content_pane_id = p.id ORDER BY w.id
                """) { row in
                guard let id = node(row, kind: "content_pane"),
                      let text = row.text("page_url")?.trimmingCharacters(in: .whitespaces), let url = URL(string: text),
                      ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return true }
                let custom = row.text("custom_title").flatMap { $0.isEmpty ? nil : $0 }
                panes[id] = (custom ?? row.text("page_title") ?? "", url)
                return true
            }
        }
        var spaceOrder: [String] = []
        var spaceTitles: [String: String] = [:]
        if tables.contains("spaces") {
            try db.each("SELECT * FROM spaces ORDER BY creation_date, id") { row in
                if let id = row.text("id") { spaceOrder.append(id); spaceTitles[id] = row.text("title") ?? "" }
                return true
            }
        }
        for root in roots where !spaceOrder.contains(root.space) { spaceOrder.append(root.space) }

        /// A tab is its panes (a split view has two or more); a group is a folder.
        var visiting = Set<Int64>()
        func items(_ parent: Int64, depth: Int = 0) -> [Item] {
            guard depth < maxFolderDepth, visiting.insert(parent).inserted else { return [] }
            defer { visiting.remove(parent) }
            return (children[parent] ?? []).flatMap { child -> [Item] in
                switch child.kind {
                case "tab":
                    return (children[child.id] ?? []).filter { $0.kind == "content_pane" }.compactMap { pane in
                        panes[pane.id].map { .link(title: $0.title, url: $0.url) }
                    }
                case "group":
                    let inside = items(child.id, depth: depth + 1)
                    guard !inside.isEmpty else { return [] }
                    let title = groups[child.id].flatMap { $0.isEmpty ? nil : $0 } ?? "Group"
                    return [.folder(Folder(title: title, children: inside))]
                default:
                    return []
                }
            }
        }
        func links(_ list: [Item]) -> [(title: String, url: URL)] {
            list.flatMap { item -> [(title: String, url: URL)] in
                switch item {
                case .link(let title, let url): return [(title, url)]
                case .folder(let folder): return links(folder.children)
                }
            }
        }
        var result = ArcSidebar()
        var untitled = 0
        for space in spaceOrder {
            let containers = roots.filter { $0.space == space }
            result.favorites += containers.filter { $0.kind == "favorites" }.flatMap { links(items($0.id)) }
            let pinned = containers.filter { $0.kind == "pinned_container" }.flatMap { items($0.id) }
            guard !pinned.isEmpty else { continue }
            var title = spaceTitles[space] ?? ""
            if title.isEmpty {
                untitled += 1
                title = untitled == 1 ? untitledSpace : "\(untitledSpace) \(untitled)"
            }
            result.spaces.append(.init(title: title, icon: nil, pinned: pinned))
        }
        return result
    }
}

/// Dia's page encryption (see readDiaSpaces). Pages are 4096 bytes; the first 16 bytes of
/// the file are the salt (where SQLite's magic would be); each page ends with a 16-byte
/// IV and a 64-byte HMAC-SHA512 of its ciphertext, IV and little-endian page number.
enum DiaDatabase {
    static let pageSize = 4096, reserved = 80, ivSize = 16, macSize = 64, saltSize = 16
    static let maximumBytes = 256 * 1024 * 1024
    static let magic = [UInt8]("SQLite format 3\0".utf8)
    private static let saltKey = Data(base64Encoded: "iOe1Ue/XtonbieE/5m1nAgewvWQlePHRcKnoU10EyOM=") ?? Data()

    /// HKDF-SHA256 of the Safe Storage key, salted with HMAC-SHA256(fixed key, label), info = label.
    static func key(root: Data, label: String) -> Data {
        let info = Data(label.utf8)
        let salt = Data(HMAC<SHA256>.authenticationCode(for: info, using: SymmetricKey(data: saltKey)))
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: root), salt: salt, info: info, outputByteCount: 32)
        return key.withUnsafeBytes { Data($0) }
    }

    /// PBKDF2-HMAC-SHA512, 2 rounds, of the page key with the file's salt (each byte XOR 0x3A).
    static func macKey(_ key: Data, salt: [UInt8]) -> Data? {
        ImportCrypto.pbkdf2(password: key, salt: Data(salt.map { $0 ^ 0x3A }), rounds: 2, length: key.count,
                            prf: CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512))
    }

    /// The plain database (WAL frames up to their last commit folded in), or nil if a page doesn't verify.
    static func decrypt(main: Data, wal: Data?, key: Data) -> Data? {
        let bytes = [UInt8](main)
        guard bytes.count >= pageSize, bytes.count % pageSize == 0 else { return nil }
        var pages: [Int: ArraySlice<UInt8>] = [:]
        var count = bytes.count / pageSize
        for n in 1...count { pages[n] = bytes[(n - 1) * pageSize ..< n * pageSize] }
        let walBytes = wal.map { [UInt8]($0) } ?? []
        if !walBytes.isEmpty { count = fold(walBytes, into: &pages, count: count) }
        guard count >= 1, count <= maximumBytes / pageSize, (1...count).allSatisfy({ pages[$0] != nil }),
              let mac = macKey(key, salt: Array(bytes[0..<saltSize])) else { return nil }
        var out = [UInt8]()
        out.reserveCapacity(count * pageSize)
        for n in 1...count {
            guard let page = pages[n], let plain = decryptPage(page, number: n, key: key, mac: mac) else { return nil }
            if n == 1 {
                guard plain.count >= 100, Array(plain[0..<16]) == magic, plain[16] == 0x10, plain[17] == 0,
                      plain[20] == UInt8(reserved), plain[21] == 64, plain[22] == 32, plain[23] == 32 else { return nil }
            }
            out += plain
        }
        // File format versions 1 (rollback journal): SQLite then opens the copy without looking for a WAL.
        out[18] = 1
        out[19] = 1
        return Data(out)
    }

    static func decryptPage(_ page: ArraySlice<UInt8>, number: Int, key: Data, mac: Data) -> [UInt8]? {
        guard page.count == pageSize else { return nil }
        let base = page.startIndex
        let start = base + (number == 1 ? saltSize : 0), end = base + pageSize - reserved, tag = end + ivSize
        var signed = Data(page[start..<tag])
        withUnsafeBytes(of: UInt32(number).littleEndian) { signed.append(contentsOf: $0) }
        let expected = Data(HMAC<SHA512>.authenticationCode(for: signed, using: SymmetricKey(data: mac)))
        guard expected == Data(page[tag..<(tag + macSize)]),
              let body = ImportCrypto.cbc(CCAlgorithm(kCCAlgorithmAES), Data(page[start..<end]), key: key,
                                          iv: Data(page[end..<tag]), padding: false) else { return nil }
        return (number == 1 ? magic : []) + [UInt8](body) + [UInt8](repeating: 0, count: reserved)
    }

    /// SQLite's WAL format: a 32-byte header, then frames of a 24-byte header and one page.
    /// Frames count only up to the last commit whose running checksum matches.
    static func fold(_ wal: [UInt8], into pages: inout [Int: ArraySlice<UInt8>], count: Int) -> Int {
        func be(_ i: Int) -> UInt32 { UInt32(wal[i]) << 24 | UInt32(wal[i + 1]) << 16 | UInt32(wal[i + 2]) << 8 | UInt32(wal[i + 3]) }
        guard wal.count >= 32 else { return count }
        let magicWord = be(0)
        guard magicWord == 0x377F_0682 || magicWord == 0x377F_0683, Int(be(8)) == pageSize else { return count }
        let bigEndian = magicWord & 1 == 1
        func word(_ i: Int) -> UInt32 {
            bigEndian ? be(i) : UInt32(wal[i]) | UInt32(wal[i + 1]) << 8 | UInt32(wal[i + 2]) << 16 | UInt32(wal[i + 3]) << 24
        }
        func checksum(_ from: Int, _ to: Int, _ start: (UInt32, UInt32)) -> (UInt32, UInt32) {
            var (s0, s1) = start
            var i = from
            while i + 8 <= to {
                s0 = s0 &+ word(i) &+ s1
                s1 = s1 &+ word(i + 4) &+ s0
                i += 8
            }
            return (s0, s1)
        }
        var sum = checksum(0, 24, (0, 0))
        guard sum == (be(24), be(28)) else { return count }
        let salt = wal[16..<24]
        var pending: [Int: ArraySlice<UInt8>] = [:]
        var count = count
        var at = 32
        while at + 24 + pageSize <= wal.count, wal[(at + 8)..<(at + 16)] == salt {
            sum = checksum(at, at + 8, sum)
            sum = checksum(at + 24, at + 24 + pageSize, sum)
            guard sum == (be(at + 16), be(at + 20)) else { break }
            let number = Int(be(at))
            guard number > 0 else { break }
            pending[number] = wal[(at + 24)..<(at + 24 + pageSize)]
            let commit = Int(be(at + 4))
            if commit > 0 {
                pages.merge(pending) { $1 }
                pending.removeAll()
                count = commit
            }
            at += 24 + pageSize
        }
        return count
    }
}
