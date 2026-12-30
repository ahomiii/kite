import Foundation
import WebKit

/// Generic element hiding (`##.ad-banner`, `###sponsored`, no domain) the way Brave
/// and uBlock Origin do it, instead of WebKit's content-rule stylesheet.
///
/// WebKit turns every generic `css-display-none` rule into one global stylesheet that
/// every document and frame parses and matches: with EasyList + EasyList Cookie
/// (~29,000 selectors) that costs 10–30 ms per page load (`blocker-smoke.sh` page-load
/// benchmark). Here a small document-start script in BlockerKit's world reports the
/// ids and classes the page uses (as the parser and the page add them); native code
/// answers with only the selectors keyed by them, which go into one constructed
/// stylesheet. A selector that wants a piece of an id or class (`div[id^="ad-"]`) is sent
/// once the page has one like that (`textKey`); what is left ("highly generic", e.g.
/// `[data-ad-module]`) goes with the first answer.
///
/// `$generichide`, `$elemhide` and `$document` exceptions turn it off for a page,
/// as does the per-site switch.
struct GenericCosmeticIndex: Sendable {
    /// Token (`#id`, `.class`, `@host`, `<tag`) → selectors that require it.
    var tokens: [String: [String]] = [:]
    /// Selectors that cannot be keyed; applied to every page.
    var always: [String] = []
    /// Pages where generic hiding is off (`PopupRule.block` = the exception applies).
    var exceptions: [PopupRule] = []

    var selectorCount: Int { tokens.values.reduce(always.count) { $0 + $1.count } }

    /// On disk: `{"exceptions": [...], "lines": "token\tselector\n…"}`, sorted by token,
    /// the unkeyed selectors under the empty token. Loaded into `CompactGenericIndex`.
    struct File: Codable {
        var exceptions: [PopupRule]
        var lines: String
    }

    func encoded() throws -> Data {
        var lines = ""
        for selector in always { lines += "\t\(selector)\n" }
        for token in tokens.keys.sorted() { for selector in tokens[token]! { lines += "\(token)\t\(selector)\n" } }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(File(exceptions: exceptions, lines: lines))
    }

    static func build(selectors: [String], exceptionsJSON: String?) -> GenericCosmeticIndex {
        var index = GenericCosmeticIndex()
        var seen = Set<String>()
        for rule in selectors {
            for selector in splitSelectorList(rule) where isSafeSelector(selector) && seen.insert(selector).inserted {
                if let token = key(for: selector) { index.tokens[token, default: []].append(selector) }
                else { index.always.append(selector) }
            }
        }
        if let exceptionsJSON, let rules = try? PopupRuleExtraction.all(fromRuleListJSON: Data(exceptionsJSON.utf8)) {
            index.exceptions = rules
        }
        return index
    }

    /// A selector, and only a selector: the page's stylesheet gets `<selector>{display:none!important}`
    /// (the first answer parsed as a whole, `replaceSync`), so a `{` or `}` in a list's selector
    /// (`##html{background:url(…)}`, which neither the converter nor WebKit's lists see here) would
    /// add CSS of the list's own to every page. A comment opener would swallow the rules after it.
    /// Braces inside a quoted attribute value (`[data-x='{"a":1}']`) are not blocks.
    static func isSafeSelector(_ selector: String) -> Bool {
        // None of the characters below: the usual case, decided on the bytes.
        if !selector.utf8.contains(where: { $0 == 0x0A || $0 == 0x0D || $0 == 0x7B || $0 == 0x7D || $0 == 0x2F }) { return true }
        if selector.contains(where: { $0 == "\n" || $0 == "\r" }) { return false }
        guard selector.contains(where: { $0 == "{" || $0 == "}" || $0 == "/" }) else { return true }
        let unquoted = selector.replacingOccurrences(of: #"'[^']*'|"[^"]*""#, with: "\"\"", options: .regularExpression)
        return !unquoted.contains(where: { $0 == "{" || $0 == "}" }) && !unquoted.contains("/*")
    }

    /// A token the document must contain for `selector` to match anything: an `#id` or
    /// `.class` from any of its compounds (every compound must match some element),
    /// else the host of an `[href^="https://host/…"]` link (`@host`), else a tag name
    /// (`<amp-ad`), preferring the rightmost compound (the hidden element itself).
    /// `nil` for selectors with none (`[class^="ad-"]`): applied everywhere. Ids and
    /// classes inside `:not()`, `:is()`... do not count.
    static func key(for selector: String) -> String? {
        var compounds: [[(kind: Character, name: String)]] = [[]]
        let all = Array(selector)
        var characters = all[...]
        var atCompoundStart = true
        func identifier() -> String? {
            var name = ""
            while let character = characters.first {
                if character.isLetter || character.isNumber || character == "-" || character == "_" || character.unicodeScalars.first!.value > 127 {
                    name.append(character); characters.removeFirst()
                } else if character == "\\" {
                    characters.removeFirst()
                    var hex = ""
                    while hex.count < 6, let next = characters.first, next.isHexDigit { hex.append(next); characters.removeFirst() }
                    if !hex.isEmpty {
                        if characters.first == " " { characters.removeFirst() }
                        guard let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value), value != 0 else { return nil }
                        name.unicodeScalars.append(scalar)
                    } else if let next = characters.first {
                        name.append(next); characters.removeFirst()
                    }
                } else { break }
            }
            return name.isEmpty ? nil : name
        }
        func skipGroup(open: Character, close: Character) -> Bool {
            var depth = 0
            var quote: Character?
            while let character = characters.first {
                characters.removeFirst()
                if let q = quote { if character == "\\" { _ = characters.popFirst() } else if character == q { quote = nil }; continue }
                if character == "\"" || character == "'" { quote = character; continue }
                if character == open { depth += 1 } else if character == close { depth -= 1; if depth == 0 { return true } }
            }
            return false
        }
        while let character = characters.first {
            switch character {
            case "#", ".":
                characters.removeFirst()
                guard let name = identifier() else { return nil }
                compounds[compounds.count - 1].append((character, name))
                atCompoundStart = false
            case "[":
                let start = characters.startIndex
                guard skipGroup(open: "[", close: "]") else { return nil }
                if let host = linkHost(String(all[start..<characters.startIndex])) {
                    compounds[compounds.count - 1].append(("@", host))
                }
                atCompoundStart = false
            case ":":
                characters.removeFirst()
                if characters.first == ":" { characters.removeFirst() }
                _ = identifier()
                if characters.first == "(" { guard skipGroup(open: "(", close: ")") else { return nil } }
                atCompoundStart = false
            case " ", ">", "+", "~", "\t", "\n":
                characters.removeFirst()
                if !atCompoundStart { compounds.append([]); atCompoundStart = true }
            case "*":
                characters.removeFirst()
                atCompoundStart = false
            case "|", ",", ")", "]", "(":
                return nil
            default:
                guard atCompoundStart, let name = identifier() else { return nil }
                compounds[compounds.count - 1].append(("<", name.lowercased()))
                atCompoundStart = false
            }
        }
        for kind in ["#", ".", "@"] as [Character] {
            for compound in compounds.reversed() {
                if let found = compound.first(where: { $0.kind == kind }) { return "\(kind)\(found.name)" }
            }
        }
        for compound in compounds.reversed() {
            if let tag = compound.first(where: { $0.kind == "<" }), !["html", "body"].contains(tag.name) { return "<\(tag.name)" }
        }
        return nil
    }

    /// For a selector `key` finds no name for (only a tag, or nothing): a text that some id, class or
    /// link host of the page must begin with, contain or end with for it to match, from a top-level
    /// `[id^="google_ads_"]`, `[class*="-dfp-"]` or `a[href^="https://go.ads.example"]`. Written as a token
    /// of its own, `[` + `#`, `.` or `@` + `^`, `*` or `$` + the text; a whole id or class (`[id="x"]`) is the
    /// plain token. Else the tag of any other compound that few pages have (`<amp-ad-exit`, `<iframe`). `nil`: none.
    /// One frame in a hundred has such an ad, and every frame used to parse and match all of these rules
    /// because it has a `<div>`. Three of them (`amp-ad-exit + div[…]:has(+ …)`) made WebKit's style pass over a
    /// page of 6,000 elements 60 ms longer, each time.
    static func textKey(for selector: String) -> String? {
        let all = Array(selector.unicodeScalars)
        var best: (length: Int, key: String)?
        var index = 0, compoundStart = 0
        var rareTag: String?
        func quoted(from start: Int) -> Int? {   // the index after the closing quote
            var i = start + 1
            while i < all.count, all[i] != all[start] { i += all[i] == "\\" ? 2 : 1 }
            return i < all.count ? i + 1 : nil
        }
        while index < all.count {
            switch all[index] {
            case ",", "\\": return nil
            case " ", ">", "+", "~": index += 1; compoundStart = index
            case "(":   // what is inside :not(), :is(), :has() … says nothing about this element
                var depth = 0
                repeat {
                    guard index < all.count else { return nil }
                    if all[index] == "\"" || all[index] == "'" { guard let end = quoted(from: index) else { return nil }; index = end; continue }
                    if all[index] == "(" { depth += 1 } else if all[index] == ")" { depth -= 1 }
                    index += 1
                } while depth > 0
            case "[":
                let open = index
                index += 1
                let nameStart = index
                while index < all.count, !"^$*~|= ]".unicodeScalars.contains(all[index]) { index += 1 }
                let name = String(String.UnicodeScalarView(all[nameStart..<index]))
                var operation: Unicode.Scalar = "="
                if index + 1 < all.count, all[index] != "=", all[index + 1] == "=" { operation = all[index]; index += 1 }
                guard index + 1 < all.count, all[index] == "=", all[index + 1] == "\"" || all[index + 1] == "'", let end = quoted(from: index + 1) else {
                    // `[data-x]`, an unquoted value: nothing to take from it, skip it.
                    while index < all.count, all[index] != "]" {
                        if all[index] == "\"" || all[index] == "'" { guard let end = quoted(from: index) else { return nil }; index = end } else { index += 1 }
                    }
                    index += 1
                    continue
                }
                let value = String(String.UnicodeScalarView(all[(index + 2)..<(end - 1)]))
                index = end
                let plain = index < all.count && all[index] == "]"   // no case flag after the value
                while index < all.count, all[index] != "]" { index += 1 }
                index += 1
                let tag = String(String.UnicodeScalarView(all[compoundStart..<open]))
                if plain, let key = textKey(attribute: name, operation: operation, value: value, tag: tag), value.count > best?.length ?? 0 {
                    best = (value.count, key)
                }
            default:
                if index == compoundStart, all[index].properties.isAlphabetic {
                    while index < all.count, all[index].properties.isAlphabetic || all[index].properties.numericType != nil || all[index] == "-" { index += 1 }
                    let tag = String(String.UnicodeScalarView(all[compoundStart..<index])).lowercased()
                    if !commonTags.contains(tag), rareTag == nil || (tag.contains("-") && rareTag?.contains("-") == false) { rareTag = tag }
                } else {
                    index += 1
                }
            }
        }
        return best?.key ?? rareTag.map { "<" + $0 }
    }

    /// Tags nearly every page has: no reason to wait for one.
    private static let commonTags: Set<String> = ["html", "head", "body", "div", "a", "p", "span", "img", "script", "style", "link", "meta", "ul", "li"]

    private static func textKey(attribute: String, operation: Unicode.Scalar, value: String, tag: String) -> String? {
        guard !value.isEmpty, !value.contains(where: { $0 == "\\" || $0.isWhitespace || $0.isNewline }) else { return nil }
        switch (attribute, operation) {
        case ("id", "="): return "#" + value
        case ("class", "="), ("class", "~"): return "." + value
        // A class list begins with its first class and ends with its last one.
        case ("id", "^"), ("id", "*"), ("id", "$"): return "[#\(operation)\(value)"
        case ("class", "^"), ("class", "*"), ("class", "$"): return "[.\(operation)\(value)"
        case ("href", "^") where tag == "a" || tag.hasPrefix("a["):
            for scheme in ["https://", "http://"] where value.hasPrefix(scheme) {
                let host = value.dropFirst(scheme.count)
                let allowed = host.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "." || $0 == "-" }
                return allowed && host.contains(".") ? "[@^\(host)" : nil
            }
            return nil
        default: return nil
        }
    }

    /// `[href^="https://ads.example/x"]` → `ads.example`: a link must have that host. Only
    /// when the prefix contains the whole host (a `/`, `:` or `?` follows it).
    static func linkHost(_ attribute: String) -> String? {
        let compact = attribute.replacingOccurrences(of: " ", with: "")
        guard compact.hasPrefix("[href^=") else { return nil }
        var value = compact.dropFirst("[href^=".count).dropLast()   // drop "]"
        if value.hasSuffix("i") || value.hasSuffix("s") { return nil }   // case flags
        guard let quote = value.first, quote == "\"" || quote == "'", value.last == quote, value.count >= 2 else { return nil }
        value = value.dropFirst().dropLast()
        for scheme in ["https://", "http://", "//"] where value.hasPrefix(scheme) {
            let rest = value.dropFirst(scheme.count)
            guard let end = rest.firstIndex(where: { "/:?".contains($0) }) else { return nil }
            let host = rest[..<end].lowercased()
            guard host.contains("."), !host.contains("*"), !host.contains("\\") else { return nil }
            return host
        }
        return nil
    }

    /// Splits `a, b:is(c, d), [x="1,2"]` at its top-level commas.
    static func splitSelectorList(_ list: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        var quote: Character?
        var escaped = false
        for character in list {
            if escaped { current.append(character); escaped = false; continue }
            if character == "\\" { current.append(character); escaped = true; continue }
            if let open = quote {
                if character == open { quote = nil }
                current.append(character); continue
            }
            switch character {
            case "\"", "'": quote = character
            case "(", "[": depth += 1
            case ")", "]": depth -= 1
            case "," where depth == 0:
                let part = current.trimmingCharacters(in: .whitespaces)
                if !part.isEmpty { parts.append(part) }
                current = ""
                continue
            default: break
            }
            current.append(character)
        }
        let part = current.trimmingCharacters(in: .whitespaces)
        if !part.isEmpty { parts.append(part) }
        return parts
    }
}

/// A loaded index, read from a memory-mapped binary file (`GenericIndexFile`): its
/// pages are clean and shared with the file cache, so the ~29,000 selectors cost the
/// app's memory footprint nothing, and opening it decodes nothing. Lookups are a
/// binary search over the sorted token table; selectors become `String`s only when a
/// page needs them.
final class CompactGenericIndex: @unchecked Sendable {
    /// The whole file (mapped).
    private let data: Data
    private let tokenCount: Int
    private let selectorTable: Int
    private let text: Int
    /// The unkeyed selectors (applied to every page).
    private(set) var always: [String] = []
    /// The tokens that stand for a piece of an id, class or link host (`GenericCosmeticIndex.textKey`).
    private(set) var textKeys: [TextKey] = []
    /// The same, by the first byte of the text for the ones that begin a name; the few others in `loose`.
    private var starts: [[TextKey]] = []
    private var loose: [TextKey] = []
    /// Pages where generic hiding is off (`$generichide`, `$elemhide`, `$document` exceptions).
    let exceptions: PopupRuleTable

    init(mapped data: Data, exceptions: PopupRuleTable) throws {
        guard data.count >= GenericIndexFile.headerSize,
              data.prefix(4).elementsEqual(GenericIndexFile.magic) else { throw BlockerError("bad generic index") }
        func word(_ offset: Int) -> Int { data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) } }
        tokenCount = word(4)
        let selectorCount = word(8)
        selectorTable = GenericIndexFile.headerSize + tokenCount * 16
        text = selectorTable + selectorCount * 8
        guard text <= data.count else { throw BlockerError("truncated generic index") }
        self.data = data
        self.exceptions = exceptions
        appendSelectors(for: UnsafeRawBufferPointer(start: nil, count: 0), to: &always)
        textKeys = readTextKeys()
        loose = textKeys.filter { $0.operation != 0x5E }
        starts = Array(repeating: [], count: textKeys.isEmpty ? 0 : 256)
        for key in textKeys where key.operation == 0x5E { starts[Int(key.text[0])].append(key) }
    }

    static func mark(_ kind: Int, _ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8, _ e: UInt8, in bits: inout [UInt8]) {
        let head = ((kind * 131 + Int(a)) * 131 + Int(b)) * 131 + Int(c)
        let hash = (head * 131 + Int(d)) * 131 + Int(e)
        let step = (hash >> 12) | 1
        for i in 0..<4 {
            let bit = (hash + i * step) & 65535
            bits[bit >> 3] |= 1 << (bit & 7)
        }
    }

    /// Four Bloom filter bits per hashed (kind, first five ASCII characters) prefix. A collision
    /// merely asks native code to check an extra token. Short and non-ASCII names
    /// bypass this filter, as do tags, hosts and the attribute fallback marker.
    func includePrefixes(in bits: inout [UInt8]) {
        data.withUnsafeBytes { bytes in
            func word(_ i: Int) -> Int { Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt32.self))) }
            for i in 0..<tokenCount {
                let row = GenericIndexFile.headerSize + i * 16
                let start = text + word(row)
                guard word(row + 4) >= 6, start <= bytes.count - 6 else { continue }
                let kind = Int(bytes[start])
                guard kind == 35 || kind == 46 else { continue }
                Self.mark(kind, bytes[start+1], bytes[start+2], bytes[start+3], bytes[start+4], bytes[start+5], in: &bits)
            }
        }
    }

    #if DEBUG
    /// Every whole id and class in the table.
    var names: [String] {
        data.withUnsafeBytes { bytes in
            func word(_ i: Int) -> Int { Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt32.self))) }
            return (0..<tokenCount).compactMap { i in
                let row = GenericIndexFile.headerSize + i * 16, start = text + word(row), length = word(row + 4)
                guard length > 1, bytes[start] == 35 || bytes[start] == 46 else { return nil }
                return String(decoding: bytes[start..<(start + length)], as: UTF8.self)
            }
        }
    }
    #endif

    /// The text keys `token` (its kind first, then the id, class or host) answers to.
    func forEachTextKey(of token: UnsafeRawBufferPointer, _ body: (TextKey) -> Void) {
        guard token.count > 1, !starts.isEmpty, token[0] != 0x3C else { return }   // none is about tags
        for key in starts[Int(token[1])] where key.matches(token) { body(key) }
        for key in loose where key.matches(token) { body(key) }
    }

    struct TextKey {
        /// `#`, `.` or `@`: which of the page's tokens it is about.
        let kind: UInt8
        /// `^`, `*` or `$`.
        let operation: UInt8
        let text: [UInt8]
        /// The key as a token, which its selectors are under.
        let token: String

        /// Whether the page's `token` (its kind first, then the id, class or host) has the text in its place.
        func matches(_ token: UnsafeRawBufferPointer) -> Bool {
            guard token.count > text.count, token[0] == kind else { return false }
            return text.withUnsafeBytes { text in
                let start = token.baseAddress! + 1, length = token.count - 1
                switch operation {
                case 0x5E: return memcmp(start, text.baseAddress!, text.count) == 0
                case 0x24: return memcmp(start + (length - text.count), text.baseAddress!, text.count) == 0
                default: return memmem(start, length, text.baseAddress!, text.count) != nil
                }
            }
        }
    }

    /// The tokens that begin with `[`: one run of the sorted table (no id, class, tag or host token does).
    private func readTextKeys() -> [TextKey] {
        data.withUnsafeBytes { file in
            func word(_ offset: Int) -> Int { Int(UInt32(littleEndian: file.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }
            func token(_ index: Int) -> UnsafeRawBufferPointer {
                let record = GenericIndexFile.headerSize + index * 16, start = text + word(record)
                return UnsafeRawBufferPointer(rebasing: file[start..<(start + word(record + 4))])
            }
            var low = 0, high = tokenCount
            while low < high {
                let mid = (low + high) / 2
                if let first = token(mid).first, first >= 0x5B { high = mid } else { low = mid + 1 }
            }
            var keys: [TextKey] = []
            while low < tokenCount {
                let bytes = token(low)
                guard bytes.first == 0x5B else { break }
                if bytes.count > 3 {
                    keys.append(TextKey(kind: bytes[1], operation: bytes[2], text: Array(bytes[3...]), token: String(decoding: bytes, as: UTF8.self)))
                }
                low += 1
            }
            return keys
        }
    }

    /// Appends the selectors keyed by `token`; whether there were any.
    @discardableResult
    func appendSelectors(for token: UnsafeRawBufferPointer, to out: inout [String]) -> Bool {
        data.withUnsafeBytes { file in
            @inline(__always) func word(_ offset: Int) -> Int { Int(UInt32(littleEndian: file.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }
            /// The first eight bytes as a number that orders as they do (a shorter text: zeros);
            /// `nil` where there are not eight bytes to read.
            @inline(__always) func head(_ bytes: UnsafeRawBufferPointer, _ start: Int, _ length: Int) -> UInt64? {
                guard start + 8 <= bytes.count else { return nil }
                let value = UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: start, as: UInt64.self))
                return length >= 8 ? value : length == 0 ? 0 : value & (UInt64.max << UInt64(64 - length * 8))
            }
            var tokenHead: UInt64 = 0
            for position in 0..<8 { tokenHead = tokenHead << 8 | (position < token.count ? UInt64(token[position]) : 0) }
            var low = 0, high = tokenCount - 1
            while low <= high {
                let mid = (low + high) / 2
                let record = GenericIndexFile.headerSize + mid * 16
                let start = text + word(record), length = word(record + 4)
                // Most steps are decided by the first bytes; the rest compare the whole token.
                if let found = head(file, start, length), found != tokenHead {
                    if found < tokenHead { low = mid + 1 } else { high = mid - 1 }
                    continue
                }
                let order = GenericIndexFile.compare(UnsafeRawBufferPointer(rebasing: file[start..<(start + length)]), token)
                if order < 0 { low = mid + 1 } else if order > 0 { high = mid - 1 } else {
                    let first = word(record + 8), count = word(record + 12)
                    for index in first..<(first + count) {
                        let entry = selectorTable + index * 8
                        let from = text + word(entry)
                        out.append(String(decoding: file[from..<(from + word(entry + 4))], as: UTF8.self))
                    }
                    return count > 0
                }
            }
            return false
        }
    }
}

/// The on-disk form of one component's generic index, written once per rule set
/// (`<BlockerKit>/Mapped/<sha>-g2.bin`, its exceptions as a `PopupRuleTable` in
/// `<sha>-g2.exceptions.bin`) and memory-mapped:
///
///     "KGI1" | tokenCount u32 | selectorCount u32 | reserved u32
///     tokens: tokenCount × (textOffset, length, firstSelector, selectorCount) u32, sorted by bytes
///     selectors: selectorCount × (textOffset, length) u32
///     text: token and selector bytes
///
/// All integers little-endian; the unkeyed (`always`) selectors are under the empty token. The lists' JSON
/// keys a selector by a name or a tag; here one that has only a tag, or nothing, gets its `textKey`.
enum GenericIndexFile {
    static let magic = Array("KGI1".utf8)
    static let headerSize = 16

    static func url(for source: RuleSource, paths: BlockerPaths) -> URL {
        paths.mapped.appendingPathComponent("\(source.sha256.prefix(24))-g2.bin")
    }

    static func exceptionsURL(for source: RuleSource, paths: BlockerPaths) -> URL {
        paths.mapped.appendingPathComponent("\(source.sha256.prefix(24))-g2.exceptions.bin")
    }

    /// Byte order (memcmp, then length), as the token table is sorted.
    static func compare(_ a: UnsafeRawBufferPointer, _ b: UnsafeRawBufferPointer) -> Int {
        let common = min(a.count, b.count)
        if common > 0, let x = a.baseAddress, let y = b.baseAddress {
            let order = memcmp(x, y, common)
            if order != 0 { return Int(order) }
        }
        return a.count - b.count
    }

    /// Opens the mapped index for `source`, writing it first from the JSON index if
    /// needed (first launch, new lists).
    static func open(_ source: RuleSource, paths: BlockerPaths) throws -> CompactGenericIndex {
        let binary = url(for: source, paths: paths), exceptionsFile = exceptionsURL(for: source, paths: paths)
        if let data = try? Data(contentsOf: binary, options: .alwaysMapped),
           let exceptions = try? PopupRuleTable(data: Data(contentsOf: exceptionsFile, options: .alwaysMapped)),
           let index = try? CompactGenericIndex(mapped: data, exceptions: exceptions) {
            return index
        }
        // What the version before keyed differently (the same rules, so `prune` would keep them).
        for old in ["g1.bin", "g1.exceptions.bin"] {
            try? FileManager.default.removeItem(at: paths.mapped.appendingPathComponent("\(source.sha256.prefix(24))-\(old)"))
        }
        let file = try JSONDecoder().decode(GenericCosmeticIndex.File.self, from: DataCodec.read(paths.url(for: source)))
        try PopupRuleTable.write(file.exceptions, to: exceptionsFile)
        try encode(lines: file.lines).write(to: binary, options: .atomic)
        return try CompactGenericIndex(mapped: Data(contentsOf: binary, options: .alwaysMapped),
                                       exceptions: PopupRuleTable(data: Data(contentsOf: exceptionsFile, options: .alwaysMapped)))
    }

    /// The binary index for `GenericCosmeticIndex.File.lines` ("token\tselector\n"…).
    static func encode(lines: String) -> Data {
        var groups: [[UInt8]: [ArraySlice<UInt8>]] = [:]
        let bytes = Array(lines.utf8)
        var lineStart = 0
        for index in bytes.indices where bytes[index] == 0x0A {
            if index > lineStart, let tab = bytes[lineStart..<index].firstIndex(of: 0x09), tab + 1 < index {
                let selector = bytes[(tab + 1)..<index]
                var token = Array(bytes[lineStart..<tab])
                if token.isEmpty || token[0] == 0x3C, let key = GenericCosmeticIndex.textKey(for: String(decoding: selector, as: UTF8.self)) {
                    token = Array(key.utf8)
                }
                groups[token, default: []].append(selector)
            }
            lineStart = index + 1
        }
        let tokens = groups.keys.sorted { a, b in a.withUnsafeBytes { x in b.withUnsafeBytes { y in compare(x, y) < 0 } } }
        var text: [UInt8] = []
        var tokenRecords: [UInt32] = [], selectorRecords: [UInt32] = []
        for token in tokens {
            let selectors = groups[token]!
            tokenRecords += [UInt32(text.count), UInt32(token.count), UInt32(selectorRecords.count / 2), UInt32(selectors.count)]
            text += token
            for selector in selectors {
                selectorRecords += [UInt32(text.count), UInt32(selector.count)]
                text += selector
            }
        }
        var out = Data(magic)
        for value in [UInt32(tokens.count), UInt32(selectorRecords.count / 2), 0] + tokenRecords + selectorRecords {
            withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
        }
        out.append(contentsOf: text)
        return out
    }

    /// Removes mapped tables (generic indexes and popup rules) of rule sets no longer in use, and the
    /// script tables of other versions.
    static func prune(keeping sources: [RuleSource], library: ScriptLibrary, paths: BlockerPaths) {
        let keep = Set(sources.map { String($0.sha256.prefix(24)) + "-" } + [library.tableName])
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: paths.mapped.path) else { return }
        for name in names where !keep.contains(where: { name.hasPrefix($0) }) {
            try? FileManager.default.removeItem(at: paths.mapped.appendingPathComponent(name))
        }
    }
}

/// The loaded indexes, one per component; thread-safe, read on the main thread.
final class GenericCosmetics: @unchecked Sendable {
    private let lock = NSLock()
    private var indexes: [String: CompactGenericIndex] = [:]
    private var exceptions: [String: PopupMatcher] = [:]
    /// `always` selectors of the enabled components as one stylesheet text, per enabled set.
    private var alwaysCache: [Set<String>: String] = [:]
    /// Tag token (`<div`) → its selectors as stylesheet text, per enabled set: every frame asks for the same few.
    private var tagCache: [Set<String>: [String: String]] = [:]
    /// (frame URL, top URL) → components whose `$generichide` / `$elemhide` / `$document`
    /// exceptions match this document: a document asks many times.
    private var exceptedCache = LRUCache<String, Set<String>>(capacity: 128)
    /// Site (registrable domain; frames apart) → the tokens its documents used that have
    /// selectors. A new document of the site gets their selectors in its first answer, at
    /// document start, while its DOM is still nearly empty. Every later change to the frame's
    /// stylesheet makes WebKit restyle the whole document (measured: ~70 ms per answer on
    /// CNN's front page, however few rules it adds), and most later answers on a site bring
    /// rules its other pages already needed. In memory only.
    private var siteTokens = LRUCache<String, Set<String>>(capacity: 256)
    static let maximumSiteTokens = 2000

    /// What a page needs to tell a name no rule knows, without asking (`InjectionBuilder`'s `adoptFilter`): a
    /// Bloom filter of the names' beginnings, and the pieces a rule looks for anywhere in a name.
    ///
    /// It must never be older than the rules it stands for, or a page would keep quiet about a name only the
    /// new ones know. So it carries a version, which every question brings along, and an answer to an outdated
    /// one carries the present filter (`reply` in `ContentBlocker.genericCSS`); a page that would not ask gets
    /// it pushed (`ContentBlocker.refreshTokenFilter(pushing:)`). With a new filter the page asks again for the
    /// names it had kept quiet about and the new one knows.
    struct TokenFilter: Sendable, Equatable {
        /// 0: no filter, the page asks for every name.
        var version = 0
        var bits = ""
        /// JSON array of strings.
        var fragments = "[]"

        static func == (a: Self, b: Self) -> Bool { a.bits == b.bits && a.fragments == b.fragments }

        /// The arguments of the page's `adoptFilter`.
        var arguments: String { "\(version),'\(bits)',\(fragments)" }
    }

    /// Built once off the main thread, with the indexes.
    private var filter = TokenFilter()
    private var filtersMade = 0
    var tokenFilter: TokenFilter { lock.withLock { filter } }

    #if DEBUG
    var ruleNames: [String] { lock.withLock { indexes.values.flatMap(\.names) } }
    #endif

    private static func makeFilter(_ indexes: [String: CompactGenericIndex]) -> TokenFilter {
        guard !indexes.isEmpty else { return TokenFilter() }
        var bits = [UInt8](repeating: 0, count: 8192)
        var fragments: Set<String> = []
        for index in indexes.values {
            index.includePrefixes(in: &bits)
            for key in index.textKeys where key.kind == 35 || key.kind == 46 {
                if key.operation == 94 && key.text.count >= 5 {
                    let t = key.text
                    CompactGenericIndex.mark(Int(key.kind), t[0], t[1], t[2], t[3], t[4], in: &bits)
                } else {
                    fragments.insert(String(decoding: key.text, as: UTF8.self))
                }
            }
        }
        guard let json = try? JSONEncoder().encode(fragments.sorted()) else { return TokenFilter() }
        return TokenFilter(bits: Data(bits).base64EncodedString(), fragments: String(decoding: json, as: UTF8.self))
    }

    func install(_ newIndexes: [String: CompactGenericIndex]) {
        var newFilter = Self.makeFilter(newIndexes)
        let matchers = newIndexes.mapValues { PopupMatcher(tables: [$0.exceptions]) }
        lock.withLock {
            // The same names as before (most updates): the pages' filters stay right.
            if newFilter == filter {
                newFilter.version = filter.version
            } else if !newFilter.bits.isEmpty {
                filtersMade += 1
                newFilter.version = filtersMade
            }
            filter = newFilter
            indexes = newIndexes
            exceptions = matchers
            alwaysCache = [:]
            tagCache = [:]
            exceptedCache.removeAll()
            siteTokens.removeAll()
        }
    }

    /// Whether `$generichide` / `$elemhide` / `$document` in an active component disables generic
    /// element hiding across the whole host of `url` (every path on that origin). When true, the
    /// main frame and same-origin subframes skip observer setup entirely while cross-origin frames
    /// still run generic element hiding.
    func isHostExcepted(url: URL, components: Set<String>) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return false }
        let port = url.port.map { ":\($0)" } ?? ""
        guard let root = URL(string: "\(scheme)://\(host)\(port)/"),
              let probe = URL(string: "\(scheme)://\(host)\(port)/kite-generichide-probe") else { return false }
        lock.lock()
        defer { lock.unlock() }
        let active = components.filter { indexes[$0] != nil }
        guard !active.isEmpty else { return false }
        return [url, root, probe].allSatisfy { candidate in
            active.contains { component in
                exceptions[component]?.blocks(url: candidate, opener: candidate) == true
            }
        }
    }

    /// The script's token for "class and id changes are no longer watched": from then on it can't see
    /// an element become an ad, so it gets every `textKey` selector, which a name it reported would have brought.
    static let allTextKeys = "["

    /// For a document of `url` (frame) under `topURL`: stylesheet text with the `always` selectors when
    /// `first`, and the ones `tokens` bring. `nil` when generic hiding is off there.
    func reply(tokens: [String], first: Bool, url: URL, topURL: URL?, components: Set<String>, siteMemory: Bool = true) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let active = components.filter { indexes[$0] != nil }
        guard !active.isEmpty else { return nil }
        let cacheKey = url.absoluteString + "\u{1}" + (topURL?.absoluteString ?? "")
        let excepted: Set<String>
        if let cached = exceptedCache[cacheKey] {
            excepted = cached
        } else {
            let matched = Set(indexes.keys.filter { component in
                exceptions[component]?.blocks(url: url, opener: topURL ?? url) == true
            })
            exceptedCache[cacheKey] = matched
            excepted = matched
        }
        // A `$generichide`, `$elemhide` or `$document` exception in any active component
        // disables generic element hiding across all active components (AdGuard / uBO semantics).
        guard excepted.isDisjoint(with: active) else { return nil }
        let tables = active.sorted().compactMap { indexes[$0] }
        /// One rule per selector: an invalid one is dropped alone.
        func text(_ selectors: [String]) -> String {
            var css = ""
            for selector in selectors where GenericCosmeticIndex.isSafeSelector(selector) {   // an index written before the check
                if !css.isEmpty { css += "\n" }
                css += selector
                css += "{display:none!important}"
            }
            return css
        }
        var css = ""
        func add(_ text: String) {
            guard !text.isEmpty else { return }
            if css.isEmpty { css = text } else { css += "\n"; css += text }
        }
        if first {
            if let cached = alwaysCache[active] { add(cached) } else {
                let made = text(tables.flatMap(\.always))
                alwaysCache[active] = made
                add(made)
            }
        }
        /// Adds the selectors of `token` (the unkeyed ones, under the empty token, come above).
        func collect(_ token: String) -> Bool {
            let isTag = token.utf8.first == 0x3C
            if isTag, let cached = tagCache[active]?[token] { add(cached); return true }
            var found: [String] = [], token = token
            token.withUTF8 { bytes in
                guard !bytes.isEmpty else { return }
                for table in tables { table.appendSelectors(for: UnsafeRawBufferPointer(bytes), to: &found) }
            }
            guard !found.isEmpty else { return false }
            let made = text(found)
            if isTag { tagCache[active, default: [:]][token] = made }
            add(made)
            return true
        }
        var used: [String] = []
        var collectedKeys = Set<String>()
        for token in tokens {
            if token == Self.allTextKeys {
                for key in tables.flatMap(\.textKeys) where collectedKeys.insert(key.token).inserted { _ = collect(key.token) }
                continue
            }
            if collect(token) { used.append(token) }
            var token = token
            token.withUTF8 { bytes in
                for table in tables {
                    table.forEachTextKey(of: UnsafeRawBufferPointer(bytes)) { key in
                        guard collectedKeys.insert(key.token).inserted, collect(key.token) else { return }
                        used.append(key.token)   // the key, not this page's own name for it
                    }
                }
            }
        }
        // The site's earlier documents: their tokens' selectors now (a page's own tokens come
        // later anyway; the script skips rules it already has).
        guard siteMemory else { return css }
        let site = (url.host.map(SiteKey.registrableDomain) ?? "") + (topURL == nil ? "" : "\u{1}frame")
        var known = siteTokens[site] ?? []
        if first, !known.isEmpty {
            let asked = Set(tokens).union(collectedKeys)
            for token in known where !asked.contains(token) { _ = collect(token) }
        }
        if !used.isEmpty, known.count < Self.maximumSiteTokens {
            let before = known.count
            known.formUnion(used.prefix(Self.maximumSiteTokens - known.count))
            if known.count != before { siteTokens[site] = known }
        }
        return css
    }

    /// Every selector that applies to a page using `tokens`, `nil` where generic hiding is off (tests).
    func selectors(tokens: [String], url: URL, components: Set<String>) -> [String]? {
        reply(tokens: tokens, first: true, url: url, topURL: nil, components: components, siteMemory: false)
            .map { $0.split(separator: "\n").map { String($0.dropLast("{display:none!important}".count)) } }
    }
}

/// Answers the document-start script (`InjectionBuilder.genericCosmeticsScript`).
@MainActor
final class GenericCosmeticsHandler: NSObject, WKScriptMessageHandlerWithReply {
    nonisolated static let name = "blockerKitGeneric"
    weak var blocker: ContentBlocker?

    init(blocker: ContentBlocker) {
        self.blocker = blocker
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        replyHandler(blocker?.genericAnswer(for: message, controller: userContentController), nil)
    }
}
