import Foundation

/// Evaluates `PopupRule`s for a new window: popup URL against the rule's
/// `url-filter`, conditions against the opener (AdGuard's `$popup` semantics:
/// `$domain` and `$third-party` refer to the page that opens the window).
/// Each group is evaluated separately, like WebKit evaluates each rule list.
///
/// Most rules are domain-anchored (`^[^:]+://+([^:/]+\.)?example\.com[/:]`) and
/// match by host suffix; the rest compile their regex on first use.
///
/// The rules live in a compact binary table (`PopupRuleTable`), normally a
/// memory-mapped file written once per rule set: its pages are clean, so the ~12,000
/// popup rules add nothing to the app's memory footprint and nothing is decoded at launch.
final class PopupMatcher: @unchecked Sendable {
    private let groups: [PopupRuleTable]
    private let lock = NSLock()
    private var regexCache: [String: NSRegularExpression?] = [:]
    let ruleCount: Int

    /// In-memory tables (tests, small rule sets).
    convenience init(groups: [[PopupRule]]) {
        self.init(tables: groups.compactMap { try? PopupRuleTable(data: PopupRuleTable.encode($0)) })
    }

    init(tables: [PopupRuleTable]) {
        groups = tables
        ruleCount = tables.reduce(0) { $0 + $1.ruleCount }
    }

    /// Whether the rules block opening `url` from `opener`.
    func blocks(url: URL, opener: URL?) -> Bool {
        let text = url.absoluteString
        let lowered = Array(text.lowercased().utf8)
        let host = url.host?.lowercased() ?? ""
        var suffixes: [Substring] = []
        var label = host[...]
        while !label.isEmpty {
            suffixes.append(label)
            guard let dot = label.firstIndex(of: ".") else { break }
            label = label[label.index(after: dot)...]
        }
        let openerHost = opener?.host?.lowercased() ?? ""
        let thirdParty = openerHost.isEmpty
            || (host != openerHost && SiteKey.registrableDomain(host) != SiteKey.registrableDomain(openerHost))
        let page = Page(url: text, lowered: lowered, openerHost: openerHost,
                        openerURL: opener?.absoluteString ?? "", thirdParty: thirdParty)
        // The last matching rule decides (an exception cancels earlier blocks), so only
        // the candidate rules are checked, from the last one back.
        for group in groups {
            var hits: [Int] = []
            for suffix in suffixes { group.rules(anchoredTo: suffix, into: &hits) }
            hits.sort(by: >)
            let blocked = group.read { table -> Bool in
                // Merge the (few) domain hits into the other rules, both walked from the end.
                var otherPosition = group.otherCount - 1, hitPosition = 0
                while otherPosition >= 0 || hitPosition < hits.count {
                    let index: Int
                    if hitPosition < hits.count, otherPosition < 0 || hits[hitPosition] > table.other(otherPosition) {
                        index = hits[hitPosition]; hitPosition += 1
                    } else {
                        index = table.other(otherPosition); otherPosition -= 1
                    }
                    if applies(table.rule(index), in: table, to: page) { return table.rule(index).block }
                }
                return false
            }
            if blocked { return true }
        }
        return false
    }

    /// One question's values, prepared once for the thousands of rules checked against them.
    private struct Page {
        let url: String
        let lowered: [UInt8]
        let openerHost: String
        /// `openerHost`'s bytes when it is ASCII (nearly always): compared without making strings.
        let openerASCII: [UInt8]?
        /// Its last eight bytes, if it has that many.
        let openerTail: UInt64?
        let openerURL: String
        let thirdParty: Bool
        /// Which three-byte runs `lowered` has, hashed: a required literal whose runs are not all
        /// here is not in the URL, so most rules need no search.
        private var runs = [UInt64](repeating: 0, count: 128)

        init(url: String, lowered: [UInt8], openerHost: String, openerURL: String, thirdParty: Bool) {
            self.url = url
            self.lowered = lowered
            self.openerHost = openerHost
            self.openerURL = openerURL
            self.thirdParty = thirdParty
            openerASCII = openerHost.utf8.allSatisfy { $0 < 0x80 } ? Array(openerHost.utf8) : nil
            openerTail = openerASCII.flatMap { host in
                host.count < 8 ? nil : host.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: host.count - 8, as: UInt64.self) }
            }
            guard lowered.count >= 3 else { return }
            lowered.withUnsafeBytes { bytes in
                for start in 0...(bytes.count - 3) {
                    let bit = Self.run(bytes, at: start)
                    runs[bit >> 6] |= 1 << UInt64(bit & 63)
                }
            }
        }

        @inline(__always)
        private static func run(_ bytes: UnsafeRawBufferPointer, at start: Int) -> Int {
            let value = UInt32(bytes.loadUnaligned(fromByteOffset: start, as: UInt16.self)) << 8
                | UInt32(bytes.loadUnaligned(fromByteOffset: start + 2, as: UInt8.self))
            return Int((value &* 0x9E37_79B1) >> 19)   // 13 bits
        }

        @inline(__always)
        private func hasRun(of literal: UnsafeRawBufferPointer, at start: Int) -> Bool {
            let bit = Self.run(literal, at: start)
            return runs[bit >> 6] & (1 << UInt64(bit & 63)) != 0
        }

        /// Whether the lowercased URL contains `literal`.
        @inline(__always)
        func contains(_ literal: UnsafeRawBufferPointer) -> Bool {
            if literal.count >= 3, !hasRun(of: literal, at: 0) || !hasRun(of: literal, at: (literal.count - 3) / 2) { return false }
            return literal.isEmpty || lowered.withUnsafeBytes {
                memmem($0.baseAddress, $0.count, literal.baseAddress!, literal.count) != nil
            }
        }
    }

    /// Whether the rule matches the popup URL and its conditions hold for the opener.
    @inline(__always)
    private func applies(_ rule: PopupRuleTable.Rule, in table: PopupRuleTable.Reader, to page: Page) -> Bool {
        if rule.thirdPartyOnly && !page.thirdParty { return false }
        if rule.firstPartyOnly && page.thirdParty { return false }
        // `.any`: every URL; `.domain`: only reached through the domain index, i.e. a suffix matched.
        if rule.kind == .regex {
            if let required = table.required(rule), !page.contains(required) { return false }
            if !regexMatches(table.pattern(rule), caseSensitive: rule.caseSensitive, page.url) { return false }
        }
        guard var cursor = table.conditions(rule) else { return true }
        // if-domain, unless-domain, if-top-url, unless-top-url.
        for list in 0..<4 {
            guard let count = table.nextCount(&cursor) else { continue }
            var found = false
            for position in 0..<count where !found {
                let entry = table.entry(cursor, position)
                found = list < 2 ? Self.domainMatches(entry, page)
                    : regexMatches(String(decoding: entry, as: UTF8.self), caseSensitive: false, page.openerURL)
            }
            cursor += count * 8
            if found != (list == 0 || list == 2) { return false }
        }
        return true
    }

    /// WebKit `if-domain` entries (stored lowercased): `*example.com` covers subdomains,
    /// `example.com` is exact.
    @inline(__always)
    private static func domainMatches(_ entry: UnsafeRawBufferPointer, _ page: Page) -> Bool {
        // Nearly every entry ends in another site's name: one comparison of the last eight bytes
        // (all ASCII, and the `*` not among them) tells.
        if let tail = page.openerTail, entry.count > 8 {
            let entryTail = entry.loadUnaligned(fromByteOffset: entry.count - 8, as: UInt64.self)
            if entryTail != tail, entryTail & 0x8080_8080_8080_8080 == 0 { return false }
        }
        guard let host = page.openerASCII else { return domainMatches(String(decoding: entry, as: UTF8.self), page.openerHost) }
        guard !host.isEmpty else { return false }
        var entryEnd = entry.count, hostEnd = host.count
        while entryEnd > 0 {
            let byte = entry[entryEnd - 1]
            // Use Swift string comparison for Unicode equivalence outside ASCII.
            if byte >= 0x80 { return domainMatches(String(decoding: entry, as: UTF8.self), page.openerHost) }
            if entryEnd == 1, byte == UInt8(ascii: "*") { return hostEnd == 0 || host[hostEnd - 1] == UInt8(ascii: ".") }
            guard hostEnd > 0, host[hostEnd - 1] == byte else { return false }
            entryEnd -= 1
            hostEnd -= 1
        }
        return hostEnd == 0
    }

    private static func domainMatches(_ entry: String, _ host: String) -> Bool {
        guard !host.isEmpty else { return false }
        if entry.hasPrefix("*") {
            let domain = entry.dropFirst()
            return host == domain || host.hasSuffix("." + domain)
        }
        return host == entry
    }

    private func regexMatches(_ pattern: String, caseSensitive: Bool, _ text: String) -> Bool {
        let key = caseSensitive ? "1" + pattern : "0" + pattern
        let regex: NSRegularExpression? = lock.withLock {
            if let cached = regexCache[key] { return cached }
            let compiled = try? NSRegularExpression(pattern: pattern, options: caseSensitive ? [] : [.caseInsensitive])
            if regexCache.count >= 256 { regexCache.removeAll(keepingCapacity: true) }   // bounded
            regexCache[key] = compiled
            return compiled
        }
        guard let regex else { return false }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static let domainPrefix = #"^[^:]+://+([^:/]+\.)?"#
    private static let domainSuffix = "[/:]"

    /// The longest literal run every match must contain, or `nil` (alternation, too short).
    /// Conservative: groups and classes break runs; a quantified character is dropped.
    static func requiredLiteral(_ pattern: String) -> String? {
        var best = "", run = ""
        let characters = Array(pattern)
        var index = 0
        func flush() { if run.count > best.count { best = run }; run = "" }
        var depth = 0
        while index < characters.count {
            let character = characters[index]
            let next: Character? = index + 1 < characters.count ? characters[index + 1] : nil
            let quantified = { (position: Int) -> Bool in
                position < characters.count && "?*{".contains(characters[position])
            }
            switch character {
            case "|" where depth == 0:
                return nil
            case "(":
                depth += 1; flush(); index += 1
            case ")":
                depth -= 1; flush(); index += 1
                if quantified(index) || (index < characters.count && characters[index] == "+") { index += 1 }
            case "[":
                flush()
                index += 1
                while index < characters.count && characters[index] != "]" {
                    if characters[index] == "\\" { index += 1 }
                    index += 1
                }
                index += 1
            case "\\":
                guard let next else { index += 1; continue }
                if depth == 0, ".-/_:?=&%#~@!$,;".contains(next), !quantified(index + 2) {
                    run.append(next)
                } else {
                    flush()
                }
                index += 2
            case "{":
                flush()
                while index < characters.count && characters[index] != "}" { index += 1 }
                index += 1
            case "^", "$", ".", "*", "+", "?", "}":
                flush(); index += 1
            default:
                if depth == 0, !quantified(index + 1) { run.append(character) } else { flush() }
                index += 1
            }
        }
        flush()
        return best.count >= 3 ? best.lowercased() : nil
    }

    /// How a rule matches the popup URL: anything, a domain (host suffix) or a regex
    /// with an optional literal every match must contain (lowercased).
    enum Matcher: Equatable {
        case any
        case domain(String)
        case regex(required: String?)
    }

    static func classify(_ rule: PopupRule) -> Matcher {
        let filter = rule.filter
        if filter == ".*" || filter.isEmpty { return .any }
        var required: String?
        if filter.hasPrefix(domainPrefix) {
            // The domain right after the anchor is mandatory: a cheap necessary substring.
            var domain = ""
            var rest = filter.dropFirst(domainPrefix.count)
            while let character = rest.first {
                if rest.hasPrefix(#"\."#) { domain.append("."); rest = rest.dropFirst(2); continue }
                guard character.isLetter || character.isNumber || character == "-" || character == "_" else { break }
                domain.append(character)
                rest = rest.dropFirst()
            }
            if String(rest) == domainSuffix, !domain.isEmpty { return .domain(domain.lowercased()) }
            if domain.count >= 4 { required = domain.lowercased() }
        }
        return .regex(required: required ?? requiredLiteral(filter))
    }
}

/// One rule list in binary form (`PopupMatcher`). Layout, all integers u32 little-endian:
///
///     "KPM1" | ruleCount | domainCount | otherCount | indexes | conditions | text | 0
///     rules: ruleCount × (flags, patternOffset, patternLength, requiredOffset, requiredLength, conditions)
///     domains: domainCount × (textOffset, length, firstIndex, count), sorted by bytes
///     indexes: the other (non-domain) rules' indexes, then each domain's rule indexes, ascending
///     conditions: per rule with conditions, 4 lists (if-domain, unless-domain, if-top-url,
///                 unless-top-url): count + count × (textOffset, length); count 0xFFFFFFFF = absent
///     text
///
/// flags: bit 0 block, 1 case-sensitive, 2–3 kind (0 any, 1 domain, 2 regex), 4 third-party
/// only, 5 first-party only. `requiredOffset` 0xFFFFFFFF: no required literal;
/// `conditions` 0xFFFFFFFF: none (else the word index in the conditions area).
struct PopupRuleTable: @unchecked Sendable {
    static let magic = Array("KPM1".utf8)
    private static let none = UInt32.max
    private static let headerSize = 32, ruleSize = 24

    struct Rule {
        enum Kind { case any, domain, regex }
        fileprivate let base: Int
        fileprivate let flags: Int
        var block: Bool { flags & 1 != 0 }
        var caseSensitive: Bool { flags & 2 != 0 }
        var kind: Kind { switch (flags >> 2) & 3 { case 0: .any; case 1: .domain; default: .regex } }
        var thirdPartyOnly: Bool { flags & 16 != 0 }
        var firstPartyOnly: Bool { flags & 32 != 0 }
    }

    private let data: Data
    let ruleCount: Int
    private let domainCount: Int
    let otherCount: Int
    private let indexes: Int, conditionArea: Int, text: Int

    init(data: Data) throws {
        guard data.count >= Self.headerSize, data.prefix(4).elementsEqual(Self.magic) else { throw BlockerError("bad popup table") }
        self.data = data
        let header = (1..<7).map { i in data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self))) } }
        (ruleCount, domainCount, otherCount, indexes, conditionArea, text) = (header[0], header[1], header[2], header[3], header[4], header[5])
        guard text <= data.count, indexes <= conditionArea, conditionArea <= text else { throw BlockerError("truncated popup table") }
    }

    /// The table's bytes while `read` runs: a rule's fields are decoded when asked for, in place.
    struct Reader {
        fileprivate let file: UnsafeRawBufferPointer
        fileprivate let indexes: Int, conditionArea: Int, text: Int

        @inline(__always)
        fileprivate func word(_ offset: Int) -> Int {
            Int(UInt32(littleEndian: file.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
        }

        @inline(__always)
        fileprivate func bytes(_ record: Int) -> UnsafeRawBufferPointer {
            let start = text + word(record)
            return UnsafeRawBufferPointer(rebasing: file[start..<(start + word(record + 4))])
        }

        @inline(__always)
        func other(_ position: Int) -> Int { word(indexes + position * 4) }

        @inline(__always)
        func rule(_ index: Int) -> Rule {
            let base = PopupRuleTable.headerSize + index * PopupRuleTable.ruleSize
            return Rule(base: base, flags: word(base))
        }

        func pattern(_ rule: Rule) -> String { String(decoding: bytes(rule.base + 4), as: UTF8.self) }

        /// The literal every match must contain (lowercased).
        @inline(__always)
        func required(_ rule: Rule) -> UnsafeRawBufferPointer? {
            word(rule.base + 12) == Int(PopupRuleTable.none) ? nil : bytes(rule.base + 12)
        }

        /// Where the rule's four condition lists start, for `nextCount`.
        @inline(__always)
        func conditions(_ rule: Rule) -> Int? {
            let start = word(rule.base + 20)
            return start == Int(PopupRuleTable.none) ? nil : conditionArea + start * 4
        }

        /// The entries of the list at `cursor` (`nil`: absent); moves `cursor` to its first entry.
        @inline(__always)
        func nextCount(_ cursor: inout Int) -> Int? {
            let count = word(cursor)
            cursor += 4
            return count == Int(PopupRuleTable.none) ? nil : count
        }

        @inline(__always)
        func entry(_ list: Int, _ position: Int) -> UnsafeRawBufferPointer { bytes(list + position * 8) }
    }

    @inline(__always)
    func read<T>(_ body: (Reader) -> T) -> T {
        data.withUnsafeBytes { body(Reader(file: $0, indexes: indexes, conditionArea: conditionArea, text: text)) }
    }

    /// Appends the indexes of the rules anchored to `domain`.
    func rules(anchoredTo domain: Substring, into out: inout [Int]) {
        var key = String(domain)
        key.withUTF8 { key in
            read { table in
                var low = 0, high = domainCount - 1
                let records = Self.headerSize + ruleCount * Self.ruleSize
                while low <= high {
                    let mid = (low + high) / 2
                    let record = records + mid * 16
                    let order = GenericIndexFile.compare(table.bytes(record), UnsafeRawBufferPointer(key))
                    if order < 0 { low = mid + 1 } else if order > 0 { high = mid - 1 } else {
                        let first = table.word(record + 8)
                        for position in first..<(first + table.word(record + 12)) { out.append(table.other(position)) }
                        return
                    }
                }
            }
        }
    }

    /// The binary table for `rules` (in order).
    static func encode(_ rules: [PopupRule]) -> Data {
        var text: [UInt8] = []
        var interned: [String: (UInt32, UInt32)] = [:]
        func add(_ string: String) -> (UInt32, UInt32) {
            if let known = interned[string] { return known }
            let entry = (UInt32(text.count), UInt32(string.utf8.count))
            text += string.utf8
            interned[string] = entry
            return entry
        }
        var ruleWords: [UInt32] = [], conditionWords: [UInt32] = []
        var byDomain: [String: [UInt32]] = [:]
        var others: [UInt32] = []
        for (index, rule) in rules.enumerated() {
            let matcher = PopupMatcher.classify(rule)
            var flags: UInt32 = rule.block ? 1 : 0
            if rule.caseSensitive == true { flags |= 2 }
            let types = rule.loadType ?? []
            if types.contains("third-party") { flags |= 16 }
            if types.contains("first-party") { flags |= 32 }
            var pattern = add(rule.filter), required: (UInt32, UInt32) = (none, 0)
            switch matcher {
            case .any: others.append(UInt32(index))
            case .domain(let domain):
                flags |= 1 << 2
                pattern = add(domain)
                byDomain[domain, default: []].append(UInt32(index))
            case .regex(let literal):
                flags |= 2 << 2
                if let literal { required = add(literal) }
                others.append(UInt32(index))
            }
            var conditions = none
            if rule.ifDomain != nil || rule.unlessDomain != nil || rule.ifTopURL != nil || rule.unlessTopURL != nil {
                conditions = UInt32(conditionWords.count)
                for list in [rule.ifDomain?.map { $0.lowercased() }, rule.unlessDomain?.map { $0.lowercased() },
                             rule.ifTopURL, rule.unlessTopURL] {
                    guard let list else { conditionWords.append(none); continue }
                    conditionWords.append(UInt32(list.count))
                    for item in list { let (offset, length) = add(item); conditionWords += [offset, length] }
                }
            }
            ruleWords += [flags, pattern.0, pattern.1, required.0, required.1, conditions]
        }
        let domains = byDomain.keys.sorted { a, b in
            Array(a.utf8).withUnsafeBytes { x in Array(b.utf8).withUnsafeBytes { y in GenericIndexFile.compare(x, y) < 0 } }
        }
        var indexWords = others
        var domainWords: [UInt32] = []
        for domain in domains {
            let (offset, length) = add(domain)
            domainWords += [offset, length, UInt32(indexWords.count), UInt32(byDomain[domain]!.count)]
            indexWords += byDomain[domain]!
        }
        let indexesAt = headerSize + ruleWords.count * 4 + domainWords.count * 4
        let conditionsAt = indexesAt + indexWords.count * 4
        let textAt = conditionsAt + conditionWords.count * 4
        var out = Data(magic)
        let header: [UInt32] = [UInt32(rules.count), UInt32(domains.count), UInt32(others.count),
                                UInt32(indexesAt), UInt32(conditionsAt), UInt32(textAt), 0]
        for value in header + ruleWords + domainWords + indexWords + conditionWords {
            withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
        }
        out.append(contentsOf: text)
        return out
    }

    /// Opens the mapped table cached for `source` (popup rules JSON), writing it first if needed.
    static func url(for source: RuleSource, paths: BlockerPaths) -> URL {
        paths.mapped.appendingPathComponent("\(source.sha256.prefix(24))-p1.bin")
    }

    static func open(_ source: RuleSource, paths: BlockerPaths) throws -> PopupRuleTable {
        let url = url(for: source, paths: paths)
        if let data = try? Data(contentsOf: url, options: .alwaysMapped), let table = try? PopupRuleTable(data: data) {
            return table
        }
        let rules = try JSONDecoder().decode([PopupRule].self, from: DataCodec.read(paths.url(for: source)))
        try write(rules, to: url)
        return try PopupRuleTable(data: Data(contentsOf: url, options: .alwaysMapped))
    }

    static func write(_ rules: [PopupRule], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encode(rules).write(to: url, options: .atomic)
    }
}
