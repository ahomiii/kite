import Foundation
import PublicSuffixList

/// BlockerKit's index of the advanced rules (scriptlets, JS, CSS injection, extended CSS and
/// the `@@` exceptions that switch them off), built from `kite-filter-tool export-advanced`
/// (`FilterTool`): one rule per NDJSON line, with its sites, its exceptions already applied
/// and its scriptlet call parsed. Written once per rule set and memory-mapped, like the
/// generic hiding index: opening it decodes nothing, a lookup reads only the rules whose
/// keys the page's host names.
///
/// Matching (AdGuard's filter syntax: cosmetic rules and `$elemhide`, `$generichide`,
/// `$specifichide`, `$jsinject`, `$document` exceptions):
/// - a rule with sites applies to a host that is one of them or below one (`example.*`: any
///   public suffix); the index is keyed by those sites, so a lookup reads the rules of the
///   host's own name, each parent and each `name.*` form;
/// - a rule without sites applies everywhere but its restricted sites;
/// - `[$path=…]`: the rule's expression must match the path and query;
/// - exceptions match the page URL by their expression and their `$domain`, `$third-party`
///   and `$subdocument` conditions. Those of the highest priority (`$important` first) decide
///   together what is switched off: all CSS, generic or site-specific CSS, scripts.
///
/// File (`<BlockerKit>/Engines/<key>-k1.bin`), all integers little-endian u32:
///
///     "KAI1" | ruleCount | keyCount | refCount | listCount | 3 × reserved
///     rules: ruleCount × 14 (packed kind/flags/priority/party/frame, content, call refs,
///            permitted refs, restricted refs, URL expression, path expression, reserved)
///     keys:  keyCount × (text, length, first list entry, entries), sorted by bytes
///     refs:  refCount × (text, length)
///     lists: listCount × rule number
///     text
///
/// Keys: `d<site>` (rules limited to that site), `h<host>` / `l<label>` (exceptions without
/// sites, by the host or first label their `||` pattern starts with), `t` (other exceptions
/// without sites), `g` (rules for every site).
final class AdvancedIndex: @unchecked Sendable {
    enum Kind: UInt32 { case css = 1, js = 2, scriptlet = 3, exception = 4 }

    struct Disables: OptionSet, Sendable {
        let rawValue: UInt32
        static let css = Disables(rawValue: 1)
        static let genericCSS = Disables(rawValue: 2)
        static let specificCSS = Disables(rawValue: 4)
        static let scripts = Disables(rawValue: 8)
    }

    static let magic = Array("KAI1".utf8)
    static let headerSize = 32
    static let ruleWords = 14
    static let none = UInt32.max

    private let data: Data
    let ruleCount: Int
    private let keyCount: Int
    private let rulesStart: Int
    private let keysStart: Int
    private let refsStart: Int
    private let listsStart: Int
    private let textStart: Int

    private let regexLock = NSLock()
    private var regexes: [String: NSRegularExpression?] = [:]

    init(mapped data: Data) throws {
        guard data.count >= Self.headerSize, data.prefix(4).elementsEqual(Self.magic) else { throw BlockerError("bad advanced index") }
        func word(_ offset: Int) -> Int { data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) } }
        ruleCount = word(4)
        keyCount = word(8)
        let refCount = word(12), listCount = word(16)
        rulesStart = Self.headerSize
        keysStart = rulesStart + ruleCount * Self.ruleWords * 4
        refsStart = keysStart + keyCount * 16
        listsStart = refsStart + refCount * 8
        textStart = listsStart + listCount * 4
        guard textStart <= data.count else { throw BlockerError("truncated advanced index") }
        self.data = data
    }

    // MARK: - Reading

    /// `body` with the file's bytes and a little-endian word reader.
    @inline(__always)
    private func withFile<T>(_ body: (UnsafeRawBufferPointer, (Int) -> Int) -> T) -> T {
        data.withUnsafeBytes { file in
            body(file) { Int(UInt32(littleEndian: file.loadUnaligned(fromByteOffset: $0, as: UInt32.self))) }
        }
    }

    /// The rule numbers stored under `key` (ascending), empty if none.
    private func list(_ key: [UInt8], file: UnsafeRawBufferPointer, word: (Int) -> Int) -> Range<Int> {
        var low = 0, high = keyCount - 1
        while low <= high {
            let mid = (low + high) / 2
            let record = keysStart + mid * 16
            let start = textStart + word(record), length = word(record + 4)
            let order = key.withUnsafeBytes { GenericIndexFile.compare(UnsafeRawBufferPointer(rebasing: file[start..<(start + length)]), $0) }
            if order < 0 { low = mid + 1 } else if order > 0 { high = mid - 1 } else {
                let first = word(record + 8)
                return first..<(first + word(record + 12))
            }
        }
        return 0..<0
    }

    private func string(_ offset: Int, _ length: Int, file: UnsafeRawBufferPointer) -> String {
        let start = textStart + offset
        return String(decoding: file[start..<(start + length)], as: UTF8.self)
    }

    private func refs(_ first: Int, _ count: Int, file: UnsafeRawBufferPointer, word: (Int) -> Int) -> [String] {
        (first..<(first + count)).map { index in
            let record = refsStart + index * 8
            return string(word(record), word(record + 4), file: file)
        }
    }

    /// Whether `host` is `domain` or below it (`name.*`: below `name.<host's public suffix>`).
    private static func hostMatches(_ host: UnsafeRawBufferPointer, _ domain: UnsafeRawBufferPointer, suffix: () -> [UInt8]?) -> Bool {
        if domain.count > 2, domain[domain.count - 2] == UInt8(ascii: "."), domain[domain.count - 1] == UInt8(ascii: "*") {
            guard let suffix = suffix() else { return false }
            let name = UnsafeRawBufferPointer(rebasing: domain[0..<(domain.count - 2)])
            let total = name.count + 1 + suffix.count
            guard host.count >= total else { return false }
            let start = host.count - total
            if start > 0, host[start - 1] != UInt8(ascii: ".") { return false }
            guard memcmp(host.baseAddress! + start, name.baseAddress!, name.count) == 0,
                  host[start + name.count] == UInt8(ascii: ".") else { return false }
            return suffix.withUnsafeBytes { memcmp(host.baseAddress! + start + name.count + 1, $0.baseAddress!, suffix.count) == 0 }
        }
        guard host.count >= domain.count, !domain.isEmpty else { return false }
        let start = host.count - domain.count
        if start > 0, host[start - 1] != UInt8(ascii: ".") { return false }
        if start == 0, host.count != domain.count { return false }
        return memcmp(host.baseAddress! + start, domain.baseAddress!, domain.count) == 0
    }

    private func regex(_ pattern: String) -> NSRegularExpression? {
        regexLock.withLock {
            if let cached = regexes[pattern] { return cached }
            let compiled = try? NSRegularExpression(pattern: pattern)
            regexes[pattern] = compiled
            return compiled
        }
    }

    private func matches(_ pattern: String, _ text: String) -> Bool {
        guard let regex = regex(pattern) else { return false }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    /// The lookup keys of a host's sites: the host, each parent, then each `name.*` form
    /// (the part before the public suffix and its parents).
    static func siteKeys(host: String) -> [String] {
        var keys = [host]
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1 else { return keys }
        for index in 1..<labels.count { keys.append(labels[index...].joined(separator: ".")) }
        if let suffix = publicSuffix(host), host.hasSuffix("." + suffix) {
            let rest = host.dropLast(suffix.count + 1).split(separator: ".", omittingEmptySubsequences: false)
            for index in 0..<rest.count { keys.append(rest[index...].joined(separator: ".") + ".*") }
        }
        return keys
    }

    /// Every key a page on `host` is looked up under, in order: `d` + each of `siteKeys`, then for
    /// the host and each parent `h` + its name and `l` + its first label (both lowercased).
    /// `bytes` is the host's UTF-8, `suffix` its public suffix.
    static func forEachHostKey(host: String, bytes: [UInt8], suffix: () -> [UInt8]?, _ body: ([UInt8]) -> Void) {
        let dot = UInt8(ascii: ".")
        guard bytes.allSatisfy({ $0 < 0x80 }) else {
            for site in siteKeys(host: host) { body([UInt8(ascii: "d")] + Array(site.utf8)) }
            var labels = host.lowercased().split(separator: ".", omittingEmptySubsequences: false)[...]
            while !labels.isEmpty {
                body([UInt8(ascii: "h")] + Array(labels.joined(separator: ".").utf8))
                body([UInt8(ascii: "l")] + Array(labels.first!.utf8))
                labels = labels.dropFirst()
            }
            return
        }
        // An ASCII host (nearly always): the keys are parts of it, written into one buffer.
        var key: [UInt8] = []
        key.reserveCapacity(bytes.count + 3)
        func send(_ kind: UInt8, _ name: ArraySlice<UInt8>, star: Bool = false) {
            key.removeAll(keepingCapacity: true)
            key.append(kind)
            key.append(contentsOf: name)
            if star { key.append(dot); key.append(UInt8(ascii: "*")) }
            body(key)
        }
        let starts = [0] + bytes.indices.filter { bytes[$0] == dot }.map { $0 + 1 }
        for start in starts { send(UInt8(ascii: "d"), bytes[start...]) }
        if starts.count > 1, let suffix = suffix(), bytes.count > suffix.count, bytes.suffix(suffix.count).elementsEqual(suffix),
           bytes[bytes.count - suffix.count - 1] == dot {
            let end = bytes.count - suffix.count - 1
            for start in starts where start <= end { send(UInt8(ascii: "d"), bytes[start..<end], star: true) }
        }
        let lowered = bytes.map { (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 }
        for (index, start) in starts.enumerated() {
            send(UInt8(ascii: "h"), lowered[start...])
            send(UInt8(ascii: "l"), lowered[start..<(index + 1 < starts.count ? starts[index + 1] - 1 : lowered.count)])
        }
    }

    static func publicSuffix(_ host: String) -> String? {
        PublicSuffixList.parsePublicSuffix(host)?.0
    }

    // MARK: - Lookup

    /// What applies to a document at `url` (`subdocument`: a frame; `thirdParty`: a frame of
    /// another site than the page).
    func lookup(url: URL, subdocument: Bool, thirdParty: Bool) -> AdvancedLookup {
        guard let host = url.host, !host.isEmpty else { return AdvancedLookup() }
        var urlText = url.absoluteString
        urlText.makeContiguousUTF8()
        var pathAndQuery = url.path
        if let query = url.query, !query.isEmpty { pathAndQuery += "?" + query }
        pathAndQuery.makeContiguousUTF8()
        let hostBytes = Array(host.utf8)
        var suffixCache: [UInt8]??
        let suffix: () -> [UInt8]? = {
            if let cached = suffixCache { return cached }
            let value = Self.publicSuffix(host).map { Array($0.utf8) }
            suffixCache = .some(value)
            return value
        }

        return withFile { file, word -> AdvancedLookup in
            var seen = Set<Int>()
            var cosmetic: [Int] = []
            var exceptions: [Int] = []
            func collect(_ key: [UInt8]) {
                let range = list(key, file: file, word: word)
                for position in range {
                    let rule = word(listsStart + position * 4)
                    guard seen.insert(rule).inserted else { continue }
                    if word(rulesStart + rule * Self.ruleWords * 4) & 0xFF == Int(Kind.exception.rawValue) {
                        exceptions.append(rule)
                    } else {
                        cosmetic.append(rule)
                    }
                }
            }
            Self.forEachHostKey(host: host, bytes: hostBytes, suffix: suffix, collect)
            collect([UInt8(ascii: "t")])
            collect([UInt8(ascii: "g")])

            func applies(_ rule: Int) -> Bool {
                let base = rulesStart + rule * Self.ruleWords * 4
                let packed = word(base)
                let thirdPartyRule = (packed >> 24) & 3, frameRule = (packed >> 26) & 3
                if thirdPartyRule != 0, (thirdPartyRule == 2) != thirdParty { return false }
                if frameRule != 0, (frameRule == 2) != subdocument { return false }
                func hostMatchesAny(_ first: Int, _ count: Int) -> Bool {
                    hostBytes.withUnsafeBytes { hostBuffer in
                        (first..<(first + count)).contains { index in
                            let record = self.refsStart + index * 8
                            let start = self.textStart + word(record)
                            return Self.hostMatches(hostBuffer, UnsafeRawBufferPointer(rebasing: file[start..<(start + word(record + 4))]), suffix: suffix)
                        }
                    }
                }
                let permittedCount = word(base + 6 * 4)
                if permittedCount > 0, !hostMatchesAny(word(base + 5 * 4), permittedCount) { return false }
                let restrictedCount = word(base + 8 * 4)
                if restrictedCount > 0, hostMatchesAny(word(base + 7 * 4), restrictedCount) { return false }
                if word(base + 10 * 4) != Int(Self.none),
                   !matches(string(word(base + 9 * 4), word(base + 10 * 4), file: file), urlText) { return false }
                if word(base + 12 * 4) != Int(Self.none),
                   !matches(string(word(base + 11 * 4), word(base + 12 * 4), file: file), pathAndQuery) { return false }
                return true
            }

            var priority = -1
            var disabled = Disables()
            for rule in exceptions where applies(rule) {
                let packed = word(rulesStart + rule * Self.ruleWords * 4)
                let rulePriority = (packed >> 16) & 0xFF
                let flags = Disables(rawValue: UInt32((packed >> 8) & 0xFF))
                if rulePriority > priority { priority = rulePriority; disabled = flags }
                else if rulePriority == priority { disabled.formUnion(flags) }
            }

            var result = AdvancedLookup()
            for rule in cosmetic where applies(rule) {
                let base = rulesStart + rule * Self.ruleWords * 4
                let packed = word(base)
                guard let kind = Kind(rawValue: UInt32(packed & 0xFF)) else { continue }
                if kind == .css {
                    if disabled.contains(.css) { continue }
                    let generic = word(base + 6 * 4) == 0
                    if generic ? disabled.contains(.genericCSS) : disabled.contains(.specificCSS) { continue }
                    let content = string(word(base + 4), word(base + 8), file: file)
                    if (packed >> 8) & 1 != 0 { result.extendedCss.append(content) } else { result.css.append(content) }
                } else {
                    if disabled.contains(.scripts) { continue }
                    if kind == .js {
                        result.js.append(string(word(base + 4), word(base + 8), file: file))
                    } else {
                        let call = refs(word(base + 3 * 4), word(base + 4 * 4), file: file, word: word)
                        guard let name = call.first else { continue }
                        result.scriptlets.append(.init(name: name, args: Array(call.dropFirst())))
                    }
                }
            }
            return result
        }
    }

    /// The scriptlet calls stored under exactly `site` (uBlock Origin's `site>>` rules) with
    /// their restricted sites; no URL matching.
    func scriptlets(forSite site: String) -> [(call: AdvancedLookup.Scriptlet, restricted: [String])] {
        withFile { file, word in
            list([UInt8(ascii: "d")] + Array(site.utf8), file: file, word: word).compactMap { position in
                let rule = word(listsStart + position * 4)
                let base = rulesStart + rule * Self.ruleWords * 4
                guard word(base) & 0xFF == Int(Kind.scriptlet.rawValue) else { return nil }
                let call = refs(word(base + 3 * 4), word(base + 4 * 4), file: file, word: word)
                guard let name = call.first else { return nil }
                return (.init(name: name, args: Array(call.dropFirst())),
                        refs(word(base + 7 * 4), word(base + 8 * 4), file: file, word: word))
            }
        }
    }

    // MARK: - Building

    /// One line of the tool's export (see `Tools/kite-filter-tool/main.swift`).
    struct Exported: Decodable {
        struct Call: Decodable { var name: String; var args: [String] }
        var kind: String
        var extendedCss: Bool?
        var content: String?
        var scriptlet: Call?
        var permittedDomains: [String]?
        var restrictedDomains: [String]?
        var pathRegex: String?
        var urlPattern: String?
        var urlRegex: String?
        var thirdParty: Bool?
        var subdocument: Bool?
        var important: Bool?
        var disables: [String]?
    }

    struct Header: Decodable { var format: String; var version: Int }

    /// The index file for the tool's NDJSON export. Rules Kite does not run (an unparsed
    /// scriptlet call, or one whose name Kite's own reader reads differently) are left out.
    static func encode(export: Data) throws -> (data: Data, rules: Int, leftOut: Int) {
        let decoder = JSONDecoder()
        var lines = export.split(separator: 0x0A, omittingEmptySubsequences: true)[...]
        guard let first = lines.first, let header = try? decoder.decode(Header.self, from: first),
              header.format == "kite-advanced-rules", header.version == 1 else { throw BlockerError("not an advanced-rules export") }
        lines = lines.dropFirst()

        var text: [UInt8] = []
        var interned: [String: (UInt32, UInt32)] = [:]
        func intern(_ string: String) -> (UInt32, UInt32) {
            if let known = interned[string] { return known }
            let entry = (UInt32(text.count), UInt32(string.utf8.count))
            text.append(contentsOf: string.utf8)
            interned[string] = entry
            return entry
        }
        var refs: [UInt32] = []
        func refList(_ strings: [String]) -> (UInt32, UInt32) {
            let first = UInt32(refs.count / 2)
            for string in strings { let (offset, length) = intern(string); refs += [offset, length] }
            return (first, UInt32(strings.count))
        }
        var rules: [UInt32] = []
        var keys: [[UInt8]: [UInt32]] = [:]
        var leftOut = 0

        for line in lines {
            let rule = try decoder.decode(Exported.self, from: line)
            var kind: Kind
            var flags: UInt32 = 0
            var priority: UInt32 = 0
            var call: [String] = []
            switch rule.kind {
            case "element-hiding", "css-injection":
                kind = .css
                if rule.extendedCss == true { flags = 1 }
            case "script":
                kind = .js
            case "scriptlet":
                kind = .scriptlet
                // What runs must be what BlockerKit's checks on the rule text saw (`ScriptletCall`).
                guard let parsed = rule.scriptlet, let content = rule.content,
                      ScriptletCall.parse(content)?.name == parsed.name else { leftOut += 1; continue }
                call = [parsed.name] + parsed.args
            case "exception":
                kind = .exception
                for name in rule.disables ?? [] {
                    switch name {
                    case "css": flags |= Disables.css.rawValue
                    case "generic-css": flags |= Disables.genericCSS.rawValue
                    case "specific-css": flags |= Disables.specificCSS.rawValue
                    case "scripts": flags |= Disables.scripts.rawValue
                    default: break
                    }
                }
                priority = rule.important == true ? 2 : 1
            default:
                leftOut += 1
                continue
            }
            if kind != .exception, rule.content == nil { leftOut += 1; continue }
            func tri(_ value: Bool?) -> UInt32 { value.map { $0 ? 2 : 1 } ?? 0 }
            let number = UInt32(rules.count / ruleWords)
            let content = rule.content.map(intern) ?? (0, 0)
            let callRefs = refList(call)
            let permitted = refList(rule.permittedDomains ?? [])
            let restricted = refList(rule.restrictedDomains ?? [])
            let urlRegex = rule.urlRegex.map(intern) ?? (0, none)
            let pathRegex = rule.pathRegex.map(intern) ?? (0, none)
            rules += [kind.rawValue | flags << 8 | priority << 16 | tri(rule.thirdParty) << 24 | tri(rule.subdocument) << 26,
                      content.0, content.1, callRefs.0, callRefs.1, permitted.0, permitted.1, restricted.0, restricted.1,
                      urlRegex.0, urlRegex.1, pathRegex.0, pathRegex.1, 0]

            if let sites = rule.permittedDomains, !sites.isEmpty {
                for site in Set(sites) { keys[[UInt8(ascii: "d")] + Array(site.utf8), default: []].append(number) }
            } else if kind == .exception {
                keys[exceptionKey(rule.urlPattern ?? ""), default: []].append(number)
            } else {
                keys[[UInt8(ascii: "g")], default: []].append(number)
            }
        }

        let sortedKeys = keys.keys.sorted { a, b in a.withUnsafeBytes { x in b.withUnsafeBytes { y in GenericIndexFile.compare(x, y) < 0 } } }
        var keyRecords: [UInt32] = []
        var lists: [UInt32] = []
        for key in sortedKeys {
            let (offset, length) = intern(String(decoding: key, as: UTF8.self))
            let entries = keys[key]!
            keyRecords += [offset, length, UInt32(lists.count), UInt32(entries.count)]
            lists += entries
        }
        var out = Data(magic)
        out.reserveCapacity(headerSize + (rules.count + keyRecords.count + refs.count + lists.count) * 4 + text.count)
        for value in [UInt32(rules.count / ruleWords), UInt32(sortedKeys.count), UInt32(refs.count / 2), UInt32(lists.count), 0, 0, 0]
            + rules + keyRecords + refs + lists {
            withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
        }
        out.append(contentsOf: text)
        return (out, rules.count / ruleWords, leftOut)
    }

    /// Where an exception without sites is filed, from its AdGuard URL pattern: a `||host^`
    /// (or `||host/`, `||host:`, `||host|`) pattern under its host, a `||name.…` prefix under
    /// its first label (the pattern can only start at a label of the page's host), anything
    /// else in `t`. The rule's expression decides; the key only has to include every page it
    /// can match.
    static func exceptionKey(_ pattern: String) -> [UInt8] {
        guard pattern.hasPrefix("||") else { return [UInt8(ascii: "t")] }
        let rest = pattern.dropFirst(2)
        let host = rest.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") }
        guard !host.isEmpty, !host.hasPrefix(".") else { return [UInt8(ascii: "t")] }
        let next = rest.dropFirst(host.count).first
        if let next, "^/:|?#".contains(next), !host.hasSuffix(".") {
            return [UInt8(ascii: "h")] + Array(host.lowercased().utf8)
        }
        guard let dot = host.firstIndex(of: "."), dot > host.startIndex else { return [UInt8(ascii: "t")] }
        return [UInt8(ascii: "l")] + Array(host[..<dot].lowercased().utf8)
    }
}
