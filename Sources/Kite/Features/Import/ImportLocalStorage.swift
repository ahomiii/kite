import Foundation
import WebKit

/// Signed-in accounts need more than cookies on some sites: single-page apps keep
/// their session token in localStorage. After a browser's cookies are imported,
/// the localStorage of the sites whose sign-in came from that browser follows
/// (ImportEngine's `.siteData` step), nothing else: no ad or tracker storage.
///
/// Chromium (Chrome, Brave, Arc, Edge…): `Local Storage/leveldb`, read without
/// LevelDB: the write-ahead `.log` records and the `.ldb` tables (Snappy blocks),
/// newest sequence number wins, deletions honored. Firefox: `storage/default/
/// <origin>/ls/data.sqlite` (LSNG, optionally Snappy). Safari keeps its website
/// data in its own container format: not read. Partitioned (third-party) and
/// container storage is skipped, like partitioned cookies. IndexedDB isn't
/// imported (Chromium's is LevelDB with V8-serialized values).
extension BrowserImport {
    /// One origin's items ("https://example.com" or "https://example.com:8443").
    struct LocalStorageOrigin {
        var origin: String
        var items: [String: String]
        var host: String { URL(string: origin)?.host ?? "" }
    }

    /// Per-origin caps (WebKit's quota is 5 MB per origin).
    static let localStorageMaxItems = 2000
    static let localStorageMaxBytes = 4_500_000

    static func hasLocalStorage(_ source: Source) -> Bool {
        let fm = FileManager.default
        switch source.engine {
        case .chromium: return fm.fileExists(atPath: source.directory.appendingPathComponent("Local Storage/leveldb").path)
        case .firefox: return fm.fileExists(atPath: source.directory.appendingPathComponent("storage/default").path)
        case .safari, .orion, .duckduckgo: return false
        }
    }

    /// The localStorage of `source`, limited to origins whose registrable domain is in `sites`.
    static func readLocalStorage(_ source: Source, sites: Set<String>) throws -> [LocalStorageOrigin] {
        guard !sites.isEmpty else { return [] }
        let all: [LocalStorageOrigin]
        switch source.engine {
        case .chromium: all = try readChromiumLocalStorage(source.directory.appendingPathComponent("Local Storage/leveldb"))
        case .firefox: all = try readFirefoxLocalStorage(source.directory.appendingPathComponent("storage/default"))
        case .safari, .orion, .duckduckgo: return []
        }
        return all.filter { !$0.items.isEmpty && sites.contains(SiteOrigin.registrable($0.host.lowercased())) }
    }

    /// "https://example.com/" → "https://example.com"; nil for anything but a plain http(s) origin.
    static func normalizedOrigin(_ text: String) -> String? {
        var origin = text
        while origin.hasSuffix("/") { origin.removeLast() }
        guard !origin.contains("^"), let url = URL(string: origin), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host, !host.isEmpty, url.path.isEmpty, url.query == nil else { return nil }
        return url.port.map { "\(scheme)://\(host.lowercased()):\($0)" } ?? "\(scheme)://\(host.lowercased())"
    }

    private static func capped(_ items: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        var bytes = 0
        for (key, value) in items.sorted(by: { $0.key < $1.key }) {
            bytes += (key.utf16.count + value.utf16.count) * 2
            guard out.count < localStorageMaxItems, bytes <= localStorageMaxBytes else { break }
            out[key] = value
        }
        return out
    }

    // MARK: Chromium

    /// LevelDB keys: `_<origin>\0<key>` (key and value prefixed 0 = UTF-16LE, 1 = Latin-1),
    /// plus `META:` / `METAACCESS:` / `VERSION` bookkeeping, which is skipped.
    static func readChromiumLocalStorage(_ folder: URL) throws -> [LocalStorageOrigin] {
        let entries = try LevelDB.read(folder)
        var best: [String: [String: (seq: UInt64, value: String?)]] = [:]
        for (key, entry) in entries {
            guard key.first == UInt8(ascii: "_"), let zero = key.firstIndex(of: 0) else { continue }
            guard let originText = String(bytes: key[key.index(after: key.startIndex)..<zero], encoding: .utf8),
                  let origin = normalizedOrigin(originText),
                  let name = chromiumString(key[key.index(after: zero)...]) else { continue }
            let value = entry.value.flatMap { chromiumString($0[...]) }
            if let existing = best[origin]?[name], existing.seq > entry.seq { continue }
            best[origin, default: [:]][name] = (entry.seq, value)
        }
        return best.map { origin, items in
            LocalStorageOrigin(origin: origin, items: capped(items.compactMapValues(\.value)))
        }.sorted { $0.origin < $1.origin }
    }

    /// Chromium's encoded localStorage string: 0 + UTF-16LE, or 1 + Latin-1.
    static func chromiumString(_ bytes: ArraySlice<UInt8>) -> String? {
        guard let format = bytes.first else { return nil }
        let body = bytes.dropFirst()
        switch format {
        case 0:
            guard body.count % 2 == 0 else { return nil }
            var units: [UInt16] = []
            units.reserveCapacity(body.count / 2)
            var index = body.startIndex
            while index < body.endIndex {
                units.append(UInt16(body[index]) | UInt16(body[body.index(after: index)]) << 8)
                index = body.index(index, offsetBy: 2)
            }
            return String(decoding: units, as: UTF16.self)
        case 1:
            return String(bytes: body, encoding: .isoLatin1)
        default:
            return nil
        }
    }

    // MARK: Firefox

    /// storage/default/<scheme>+++<host>[+<port>]/ls/data.sqlite; "^" marks containers and partitions.
    static func readFirefoxLocalStorage(_ folder: URL) throws -> [LocalStorageOrigin] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return [] }
        var result: [LocalStorageOrigin] = []
        for name in names.sorted() where !name.contains("^") {
            guard let range = name.range(of: "+++") else { continue }
            let scheme = String(name[..<range.lowerBound])
            guard scheme == "https" || scheme == "http" else { continue }
            var hostPort = String(name[range.upperBound...])
            var port = ""
            if let plus = hostPort.lastIndex(of: "+"), Int(hostPort[hostPort.index(after: plus)...]) != nil {
                port = ":" + hostPort[hostPort.index(after: plus)...]
                hostPort = String(hostPort[..<plus])
            }
            guard let origin = normalizedOrigin("\(scheme)://\(hostPort)\(port)") else { continue }
            let file = folder.appendingPathComponent(name).appendingPathComponent("ls/data.sqlite")
            guard fm.fileExists(atPath: file.path), let db = try? ImportDB(copyOf: file) else { continue }
            let columns = db.columns("data")
            var items: [String: String] = [:]
            if columns.contains("compression_type") {
                try? db.each("SELECT key, conversion_type, compression_type, value FROM data") { row in
                    var bytes = [UInt8](row.blob(3))
                    if row.int(2) == 1 { guard let plain = Snappy.decompress(bytes) else { return true }; bytes = plain }
                    let value = row.int(1) == 1 ? String(decoding: bytes, as: UTF8.self) : utf16LE(bytes)
                    items[row.text(0)] = value
                    return true
                }
            } else if columns.contains("compressed") {
                try? db.each("SELECT key, compressed, value FROM data") { row in
                    var bytes = [UInt8](row.blob(2))
                    if row.int(1) != 0 { guard let plain = Snappy.decompress(bytes) else { return true }; bytes = plain }
                    items[row.text(0)] = String(decoding: bytes, as: UTF8.self)
                    return true
                }
            }
            result.append(LocalStorageOrigin(origin: origin, items: capped(items)))
        }
        return result
    }

    private static func utf16LE(_ bytes: [UInt8]) -> String {
        var units: [UInt16] = []
        var i = 0
        while i + 1 < bytes.count { units.append(UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8); i += 2 }
        return String(decoding: units, as: UTF16.self)
    }
}

// MARK: - LevelDB (read-only, just enough for localStorage)

/// Reads every live key of a LevelDB folder: `.ldb`/`.sst` tables, then the `.log`
/// write-ahead files; for each key the highest sequence number wins (a deletion
/// removes it). Corrupt or truncated parts are skipped, never trusted: every
/// length and offset is bounds-checked. Files are read, never opened for writing.
enum LevelDB {
    struct Entry { var seq: UInt64; var value: [UInt8]? }

    static let maxFileSize = 256 * 1024 * 1024

    static func read(_ folder: URL) throws -> [[UInt8]: Entry] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { throw BrowserImport.Failure.unreadable }
        var entries: [[UInt8]: Entry] = [:]
        func apply(_ key: [UInt8], _ seq: UInt64, _ value: [UInt8]?) {
            if let current = entries[key], current.seq > seq { return }
            entries[key] = Entry(seq: seq, value: value)
        }
        for name in names.sorted() {
            let file = folder.appendingPathComponent(name)
            let ext = (name as NSString).pathExtension
            guard ext == "ldb" || ext == "sst" || ext == "log",
                  let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= maxFileSize,
                  let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { continue }
            let bytes = [UInt8](data)
            if ext == "log" { readLog(bytes, apply) } else { readTable(bytes, apply) }
        }
        return entries
    }

    // MARK: Varints

    static func varint(_ bytes: [UInt8], _ index: inout Int, limit: Int? = nil) -> UInt64? {
        let end = min(limit ?? bytes.count, bytes.count)
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while index < end, shift <= 63 {
            let byte = bytes[index]
            index += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
        return nil
    }

    static func varintInt(_ bytes: [UInt8], _ index: inout Int, limit: Int? = nil) -> Int? {
        varint(bytes, &index, limit: limit).flatMap(Int.init(exactly:))
    }

    static func fixed(_ bytes: [UInt8], _ at: Int, _ width: Int) -> UInt64? {
        guard at >= 0, width >= 0, width <= bytes.count - at else { return nil }
        var value: UInt64 = 0
        for k in 0..<width { value |= UInt64(bytes[at + k]) << (8 * UInt64(k)) }
        return value
    }

    // MARK: Log (write-ahead) files

    /// 32 KB blocks of records: checksum(4) length(2) type(1) data; types 1 full,
    /// 2 first, 3 middle, 4 last. Each complete record is a WriteBatch.
    static func readLog(_ bytes: [UInt8], _ apply: ([UInt8], UInt64, [UInt8]?) -> Void) {
        let blockSize = 32 * 1024
        var index = 0
        var pending: [UInt8] = []
        var inFragment = false
        while index + 7 <= bytes.count {
            let blockEnd = (index / blockSize + 1) * blockSize
            if blockEnd - index < 7 { index = blockEnd; continue }   // block trailer padding
            guard let length = fixed(bytes, index + 4, 2).map(Int.init) else { break }
            let type = bytes[index + 6]
            let start = index + 7
            guard start + length <= min(bytes.count, blockEnd) else { break }
            let payload = bytes[start..<start + length]
            index = start + length
            switch type {
            case 1: batch([UInt8](payload), apply); inFragment = false
            case 2: pending = [UInt8](payload); inFragment = true
            case 3: if inFragment { pending += payload }
            case 4: if inFragment { pending += payload; batch(pending, apply) }; inFragment = false; pending = []
            default: if type == 0 && length == 0 { index = blockEnd }   // zeroed (preallocated) space
            }
        }
    }

    /// WriteBatch: sequence(8) count(4), then count × (tag, varint-key [, varint-value]).
    static func batch(_ bytes: [UInt8], _ apply: ([UInt8], UInt64, [UInt8]?) -> Void) {
        guard let seq = fixed(bytes, 0, 8), let count = fixed(bytes, 8, 4) else { return }
        var index = 12
        for n in 0..<min(count, 1_000_000) {
            guard index < bytes.count else { return }
            let tag = bytes[index]
            index += 1
            guard let keyLength = varintInt(bytes, &index), keyLength >= 0, keyLength <= bytes.count - index else { return }
            let key = [UInt8](bytes[index..<index + keyLength])
            index += keyLength
            switch tag {
            case 1:
                guard let valueLength = varintInt(bytes, &index), valueLength >= 0, valueLength <= bytes.count - index else { return }
                apply(key, seq &+ n, [UInt8](bytes[index..<index + valueLength]))
                index += valueLength
            case 0:
                apply(key, seq &+ n, nil)
            default:
                return
            }
        }
    }

    // MARK: Tables (.ldb / .sst)

    /// Footer (48 bytes): metaindex and index block handles, magic. The index block
    /// maps keys to data block handles; blocks are prefix-compressed entries with a
    /// restart array, followed by a type byte (0 raw, 1 Snappy) and a CRC.
    static func readTable(_ bytes: [UInt8], _ apply: ([UInt8], UInt64, [UInt8]?) -> Void) {
        guard bytes.count >= 48, fixed(bytes, bytes.count - 8, 8) == 0xdb4775248b80fb57 else { return }
        var index = bytes.count - 48
        guard varint(bytes, &index) != nil, varint(bytes, &index) != nil,   // metaindex handle (unused)
              let indexOffset = varintInt(bytes, &index), let indexSize = varintInt(bytes, &index),
              let indexBlock = block(bytes, offset: indexOffset, size: indexSize) else { return }
        for (_, handle) in entries(indexBlock) {
            var at = 0
            guard let offset = varintInt(handle, &at), let size = varintInt(handle, &at),
                  let data = block(bytes, offset: offset, size: size) else { continue }
            for (key, value) in entries(data) where key.count >= 8 {
                guard let tag = fixed(key, key.count - 8, 8) else { continue }
                let user = [UInt8](key[0..<key.count - 8])
                switch tag & 0xFF {
                case 1: apply(user, tag >> 8, value)
                case 0: apply(user, tag >> 8, nil)
                default: continue
                }
            }
        }
    }

    static func block(_ bytes: [UInt8], offset: Int, size: Int) -> [UInt8]? {
        guard offset >= 0, size >= 0, offset <= bytes.count - 5, size <= bytes.count - 5 - offset else { return nil }
        let contents = [UInt8](bytes[offset..<offset + size])
        switch bytes[offset + size] {
        case 0: return contents
        case 1: return Snappy.decompress(contents)
        default: return nil   // zstd and others: not used by Chromium's localStorage
        }
    }

    /// The (key, value) pairs of a block, prefix compression undone.
    static func entries(_ block: [UInt8]) -> [([UInt8], [UInt8])] {
        guard block.count >= 4, let restarts = fixed(block, block.count - 4, 4).flatMap(Int.init(exactly:)),
              restarts >= 0, restarts < block.count / 4 else { return [] }
        let limit = block.count - 4 - 4 * restarts
        guard limit >= 0 else { return [] }
        var result: [([UInt8], [UInt8])] = []
        var index = 0
        var last: [UInt8] = []
        while index < limit {
            guard let shared = varintInt(block, &index, limit: limit),
                  let unshared = varintInt(block, &index, limit: limit),
                  let valueLength = varintInt(block, &index, limit: limit),
                  shared >= 0, unshared >= 0, valueLength >= 0,
                  shared <= last.count,
                  unshared <= limit - index,
                  valueLength <= limit - index - unshared else { break }
            let key = Array(last[0..<shared]) + block[index..<index + unshared]
            index += unshared
            result.append((key, [UInt8](block[index..<index + valueLength])))
            index += valueLength
            last = key
        }
        return result
    }
}

/// Snappy raw-format decompression (LevelDB blocks, Firefox LSNG values).
enum Snappy {
    static func decompress(_ input: [UInt8], maxSize: Int = 64 * 1024 * 1024) -> [UInt8]? {
        var index = 0
        guard let expected = LevelDB.varintInt(input, &index), expected >= 0, expected <= maxSize else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(expected)
        while index < input.count {
            let tag = input[index]
            index += 1
            switch tag & 3 {
            case 0:
                var length = Int(tag >> 2)
                if length >= 60 {
                    let width = length - 59
                    guard let value = LevelDB.fixed(input, index, width), let parsed = Int(exactly: value) else { return nil }
                    length = parsed
                    index += width
                }
                guard length < Int.max else { return nil }
                length += 1
                guard length <= input.count - index, length <= expected - out.count else { return nil }
                out += input[index..<index + length]
                index += length
            default:
                let length: Int, offset: Int
                switch tag & 3 {
                case 1:
                    guard index < input.count else { return nil }
                    length = 4 + Int((tag >> 2) & 7)
                    offset = Int(tag & 0xE0) << 3 | Int(input[index])
                    index += 1
                case 2:
                    guard let value = LevelDB.fixed(input, index, 2) else { return nil }
                    length = 1 + Int(tag >> 2)
                    offset = Int(value)
                    index += 2
                default:
                    guard let value = LevelDB.fixed(input, index, 4), let parsed = Int(exactly: value) else { return nil }
                    length = 1 + Int(tag >> 2)
                    offset = parsed
                    index += 4
                }
                guard offset > 0, offset <= out.count, length <= expected - out.count else { return nil }
                let start = out.count - offset
                for k in 0..<length { out.append(out[start + k]) }
            }
        }
        return out.count == expected ? out : nil
    }
}

// MARK: - Writing

/// Puts imported items into Kite's localStorage: each origin is opened as an empty
/// document with that origin (`loadHTMLString` with the origin as base URL, so no
/// network request is made) in a bare, hidden web view on the profile's data store,
/// and only keys the site doesn't already have in Kite are set.
@MainActor
final class LocalStorageWriter: NSObject, WKNavigationDelegate {
    private var queue: [BrowserImport.LocalStorageOrigin]
    private let webView: WKWebView
    private var completion: ((Int) -> Void)?
    private var current: BrowserImport.LocalStorageOrigin?
    /// The load of `current`. Callbacks of an earlier origin's load (one that timed out and is
    /// cancelled by this one) are ignored: a late "cancelled" would skip this origin (and, in a
    /// chain, every one after it), a late "finished" would write this origin's items into the
    /// previous origin's localStorage.
    private var navigation: WKNavigation?
    private var generation = 0
    private var added = 0
    private static var active: Set<LocalStorageWriter> = []

    /// Calls `completion` with the number of origins that got at least one item.
    static func write(_ origins: [BrowserImport.LocalStorageOrigin], into store: WKWebsiteDataStore,
                      completion: @escaping (Int) -> Void) {
        guard !origins.isEmpty else { completion(0); return }
        let writer = LocalStorageWriter(origins, store: store, completion: completion)
        active.insert(writer)
        writer.next()
    }

    private init(_ origins: [BrowserImport.LocalStorageOrigin], store: WKWebsiteDataStore, completion: @escaping (Int) -> Void) {
        queue = origins
        let configuration = WKWebViewConfiguration()
        WebEngine.shared.useSharedPool(configuration)   // not a pool of its own (one font listing per pool)
        configuration.websiteDataStore = store
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 16, height: 16), configuration: configuration)
        self.completion = completion
        super.init()
        webView.navigationDelegate = self
    }

    private func next() {
        generation += 1
        guard !queue.isEmpty, let base = URL(string: queue[0].origin + "/") else {
            if queue.isEmpty { finish() } else { queue.removeFirst(); next() }
            return
        }
        current = queue.removeFirst()
        let token = generation
        navigation = webView.loadHTMLString("<!doctype html><meta charset=\"utf-8\"><title></title>", baseURL: base)
        // A stuck origin never blocks the import.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.generation == token else { return }
            self.next()
        }
    }

    private func finish() {
        navigation = nil
        webView.navigationDelegate = nil
        let completion = self.completion
        self.completion = nil
        Self.active.remove(self)
        completion?(added)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let current, navigation === self.navigation else { return }
        let token = generation
        let script = """
            let n = 0;
            for (const [k, v] of Object.entries(items)) {
              if (localStorage.getItem(k) === null) { try { localStorage.setItem(k, v); n++; } catch (e) { break; } }
            }
            return n;
            """
        webView.callAsyncJavaScript(script, arguments: ["items": current.items], in: nil, in: .page) { [weak self] result in
            guard let self, self.generation == token else { return }
            if case .success(let value) = result, ((value as? NSNumber)?.intValue ?? 0) > 0 { self.added += 1 }
            self.next()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if navigation === self.navigation { next() }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if navigation === self.navigation { next() }
    }
}
