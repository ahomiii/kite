import Foundation

/// Rewrites a rule list, just before WebKit compiles it, into rules that decide exactly the same
/// but cost each page less. Works on the bytes; rules it does not recognise keep theirs.
///
/// 1. **Site hiding rules by the first letters of the site.** A hiding rule for named sites
///    (`url-filter` `.*` + `if-domain`) matches every address, so for every document WebKit
///    collects all ~28,000 of them, sorts them and only then asks which name the page's site:
///    about half of what the lists cost a page load (measured). For a main frame's own document,
///    the address WebKit checks `if-domain` against is the address being loaded, so a rule for
///    `*example.com` also gets `url-filter` `://([^/]*\.)*ex`, which every address its
///    `if-domain` accepts contains. WebKit then weighs ~1,500 rules instead of all.
///    `if-domain` still decides. In a child frame `if-domain` asks the main frame's address, not
///    the frame's own, so the rule itself stays, for child frames only.
///    Two letters instead of the whole host, and only for rules in few letter groups
///    (`mostGroups`): so the lists compile as fast as before and take about 1 MB more on disk.
/// 2. **Frame conditions without repetition.** `X[^/:]+([/:?#].*)?$` accepts what `X[^/:]` does,
///    and `X([/:?#].*)?$` what `X[/:?#]` or `X$` do. WebKit makes a state machine of its own for
///    every pattern that ends in a repetition: 373 for the wildcard list's frame conditions,
///    2 without them.
/// 3. **`name.*` hiding rules by the document's own address.** A hiding rule for `amazon.*` came as `.*` + `if-frame-url`:
///    1,860 rules WebKit collected for every document, and again for every change of the address behind `#`, only to ask
///    each about the frame's address. That address is the document's, so the pattern goes into `url-filter`, beside the
///    hosts of the block rules, and nothing is left to ask. In a child frame WebKit asked about the document before
///    (the blank one, at first), so such a rule missed the frames it names; now it finds them.
/// 4. **One rule per condition.** Hiding rules that differ only in their selector become one, with the selectors listed.
/// 5. **ASCII only.** One `é` in a list makes WebKit hold and store its whole source with two
///    bytes per character (10 MB more on disk for the wildcard list).
public enum HidingIndex {
    /// Version of what is done to a list before WebKit compiles it (this and `HostUnions`), part of the compiled lists' names
    /// (`ActiveRules.nativeIdentifier`).
    static let version = "m5"

    public struct Result: Sendable {
        public var json: Data
        /// Hiding rules that got an index.
        public var indexed = 0
        /// Rules in the rewritten list; 0 when it has as many as before.
        public var rules = 0
    }

    private static let head = Array(#"{"trigger":{"resource-type":["document"],"url-filter":".*","if-domain":["#.utf8)
    private static let frameHead = Array(#"{"trigger":{"resource-type":["document"],"url-filter":".*","if-frame-url":["#.utf8)
    private static let middle = Array(#"]},"action":{"type":"css-display-none","selector":""#.utf8)
    private static let tail = Array(#""}}"#.utf8)
    private static let exception = Array(#""type":"ignore-previous-rules""#.utf8)
    private static let frameKey = Array(#"-frame-url":["#.utf8)
    private static let triggerStart = Array(#"{"trigger":{"#.utf8)

    public static func rewrite(_ json: Data) throws -> Result {
        guard json.range(of: Data(head)) != nil || json.range(of: Data(frameHead)) != nil else {   // no site hiding rules: most of the list stays as it is
            let fixed = try RuleBuilder.replacingEntries(json, containing: Data(frameKey)) { $0.withUnsafeBytes(withoutRepetition) }
            return Result(json: escaped(fixed.json), rules: 0)
        }
        let entries = try RuleBuilder.splitEntries(json)
        let output = json.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Result in
            var writer = Writer(capacity: json.count + json.count / 8)
            var index = Index()
            var result = Result(json: json)
            var changed = false
            writer.open()
            for entry in entries {
                let range = (entry.lowerBound - json.startIndex)..<(entry.upperBound - json.startIndex)
                let rule = UnsafeRawBufferPointer(rebasing: bytes[range])
                if let hiding = HidingRule(rule, head: head, middle: middle, tail: tail), index.add(hiding) {
                    let condition = rule[triggerStart.count..<(rule.count - tail.count - hiding.selector.count)]
                    index.add(Array(hiding.selector), under: triggerStart + Array(#""load-context":["child-frame"],"#.utf8) + condition)
                    result.indexed += 1
                    changed = true
                    continue
                }
                if let hiding = FrameRule(rule) {
                    index.add(hiding)
                    result.indexed += 1
                    changed = true
                    continue
                }
                if !contains(rule, frameKey), let selector = selectorStart(rule) {
                    index.add(Array(rule[selector..<(rule.count - tail.count)]), under: Array(rule[..<selector]))
                    changed = true
                    continue
                }
                // An exception undoes only what stands before it: the rules it may undo go first.
                if !index.isEmpty, contains(rule, exception) { index.flush(into: &writer) }
                writer.separate()
                if contains(rule, frameKey), let conditions = withoutRepetition(rule) {
                    writer.write(conditions)
                    changed = true
                } else {
                    writer.write(rule)
                }
            }
            index.flush(into: &writer)
            writer.close()
            result.rules = writer.rules
            // WebKit refuses a longer list as a whole; the rules as they came always fit.
            guard writer.rules <= RuleBuilder.shardLimit else { return Result(json: json, rules: entries.count) }
            if changed { result.json = Data(writer.bytes) }
            return result
        }
        var result = output
        result.json = escaped(output.json)
        return result
    }

    private static func contains(_ bytes: UnsafeRawBufferPointer, _ needle: [UInt8]) -> Bool {
        guard let base = bytes.baseAddress else { return false }
        return needle.withUnsafeBytes { memmem(base, bytes.count, $0.baseAddress!, $0.count) != nil }
    }

    /// Whether `needle` stands at `position` (the caller has checked that it fits).
    private static func equal(_ bytes: UnsafeRawBufferPointer, _ position: Int, _ needle: [UInt8]) -> Bool {
        needle.withUnsafeBytes { memcmp(bytes.baseAddress! + position, $0.baseAddress!, $0.count) == 0 }
    }

    /// Where the selector of a hiding rule starts; nil for any other rule, and one not written as `middle` and `tail` have it.
    private static func selectorStart(_ rule: UnsafeRawBufferPointer) -> Int? {
        let action = middle.dropFirst()   // `}` only: the trigger may end in something else than a list
        guard let found = action.withUnsafeBytes({ memmem(rule.baseAddress!, rule.count, $0.baseAddress!, $0.count) }) else { return nil }
        let start = UnsafeRawPointer(found) - rule.baseAddress! + action.count
        return start < rule.count - tail.count && equal(rule, rule.count - tail.count, tail) ? start : nil
    }

    // MARK: - Site hiding rules

    /// `{"trigger":{"resource-type":["document"],"url-filter":".*","if-domain":[…]},"action":{"type":"css-display-none","selector":"…"}}`,
    /// as `RuleBuilder.documentScopedCosmetics` writes them, on plain host names.
    private struct HidingRule {
        /// The host names, with their `*`.
        var sites: [UnsafeRawBufferPointer] = []
        /// The selector's text as it stands in the JSON (escapes included).
        var selector: UnsafeRawBufferPointer

        init?(_ rule: UnsafeRawBufferPointer, head: [UInt8], middle: [UInt8], tail: [UInt8]) {
            guard rule.count > head.count + middle.count + tail.count,
                  HidingIndex.equal(rule, 0, head), HidingIndex.equal(rule, rule.count - tail.count, tail) else { return nil }
            var position = head.count
            while true {
                guard position < rule.count, rule[position] == UInt8(ascii: "\"") else { return nil }
                let start = position + 1
                var end = start
                while end < rule.count, rule[end] != UInt8(ascii: "\"") {
                    let byte = rule[end]
                    let plain = (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z")) || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                        || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ".") || (byte == UInt8(ascii: "*") && end == start)
                    guard plain else { return nil }
                    end += 1
                }
                let site = UnsafeRawBufferPointer(rebasing: rule[start..<min(end, rule.count)])
                guard HidingRule.name(site).count >= Index.letters else { return nil }
                sites.append(site)
                position = end + 1
                guard position < rule.count else { return nil }
                if rule[position] == UInt8(ascii: ",") { position += 1; continue }
                break
            }
            guard position + middle.count + tail.count <= rule.count,
                  HidingIndex.equal(rule, position, middle) else { return nil }
            selector = UnsafeRawBufferPointer(rebasing: rule[(position + middle.count)..<(rule.count - tail.count)])
            // The first quote that is not escaped ends the selector: it must be the rule's end.
            var escaped = false
            for byte in selector {
                if escaped { escaped = false; continue }
                if byte == UInt8(ascii: "\\") { escaped = true } else if byte == UInt8(ascii: "\"") { return nil }
            }
            guard !escaped, !selector.isEmpty else { return nil }
        }

        static func name(_ site: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer {
            site.first == UInt8(ascii: "*") ? UnsafeRawBufferPointer(rebasing: site.dropFirst()) : site
        }
    }

    /// A hiding rule for the documents of `name.*` sites: the same with `"if-frame-url":[…]`, on patterns that start with a host
    /// and repeat nothing behind it.
    private struct FrameRule {
        /// The patterns, as the JSON writes them.
        var patterns: [[UInt8]] = []
        var selector: [UInt8]

        private static let host = Array(#"^[^:]+://+([^:/]+\\.)?"#.utf8)
        private static let repeats = Set("*+?{(".utf8)

        init?(_ source: UnsafeRawBufferPointer) {
            guard source.count > frameHead.count, HidingIndex.equal(source, 0, frameHead), let rule = withoutRepetition(source) ?? Data(source) as Data?,
                  let end = rule.range(of: Data(middle), in: frameHead.count..<rule.count), rule.suffix(tail.count).elementsEqual(tail),
                  end.upperBound < rule.count - tail.count else { return nil }
            for part in rule[frameHead.count..<end.lowerBound].split(separator: UInt8(ascii: ","), omittingEmptySubsequences: false) {
                guard part.count > Self.host.count + 2, part.first == UInt8(ascii: "\""), part.last == UInt8(ascii: "\"") else { return nil }
                let pattern = Array(part.dropFirst().dropLast())
                guard pattern.starts(with: Self.host) else { return nil }
                // A `?` in a class (`[/:?#]`) repeats nothing.
                var inClass = false
                for byte in pattern[Self.host.count...] {
                    if byte == UInt8(ascii: "[") { inClass = true } else if byte == UInt8(ascii: "]") { inClass = false }
                    if byte == UInt8(ascii: "\"") || (!inClass && Self.repeats.contains(byte)) { return nil }
                }
                patterns.append(pattern)
            }
            selector = Array(rule[end.upperBound..<(rule.count - tail.count)])
            guard !selector.isEmpty else { return nil }
        }
    }

    /// The hiding rules waiting for the next exception, joined where everything but the selector is the same.
    private struct Index {
        /// How many letters of a site's name its rules are found by: ~700 groups of ~40 rules.
        static let letters = 2
        /// A rule for sites of more groups than this keeps its one form: ~1,500 of ~26,000 rules, which had
        /// half of the index's entries and all of what it added to the compile time.
        static let mostGroups = 4

        private struct Group {
            /// The rules' text up to the selector.
            var condition: [UInt8]
            /// Joined into one rule (one rule per selector is what an invalid one costs: WebKit drops its rule).
            var plain: [UInt8] = []
            var seen = Set<[UInt8]>()
            var others: [[UInt8]] = []
        }
        private var groups: [[UInt8]: Int] = [:]
        private var order: [Group] = []
        var isEmpty: Bool { order.isEmpty }

        /// False when the rule is not worth an index.
        mutating func add(_ rule: HidingRule) -> Bool {
            var byLetters: [(letters: [UInt8], sites: [UInt8])] = []
            for site in rule.sites {
                let letters = Array(HidingRule.name(site).prefix(Self.letters))
                let quoted = [UInt8(ascii: "\"")] + site + [UInt8(ascii: "\"")]
                if let position = byLetters.firstIndex(where: { $0.letters == letters }) {
                    byLetters[position].sites += [UInt8(ascii: ",")] + quoted
                } else {
                    guard byLetters.count < Self.mostGroups else { return false }
                    byLetters.append((letters, quoted))
                }
            }
            let selector = Array(rule.selector)
            for (letters, sites) in byLetters {   // `"*example.com"` → `ex`
                let written = letters.flatMap { $0 == UInt8(ascii: ".") ? Array(#"\\."#.utf8) : [$0] }
                add(selector, under: Array(#"{"trigger":{"url-filter":"://([^/]*\\.)*"#.utf8) + written
                    + Array(#"","load-context":["top-frame"],"resource-type":["document"],"if-domain":["#.utf8) + sites + middle)
            }
            return true
        }

        mutating func add(_ rule: FrameRule) {
            for pattern in rule.patterns {
                add(rule.selector, under: Array(#"{"trigger":{"url-filter":""#.utf8) + pattern + Array(#"","resource-type":["document""#.utf8) + middle)
            }
        }

        mutating func add(_ selector: [UInt8], under condition: [UInt8]) {
            let position: Int
            if let known = groups[condition] { position = known } else {
                position = order.count
                groups[condition] = position
                order.append(Group(condition: condition))
            }
            guard order[position].seen.insert(selector).inserted else { return }
            if selector.withUnsafeBytes(SelectorShape.isPlain) {
                if !order[position].plain.isEmpty { order[position].plain.append(UInt8(ascii: ",")) }
                order[position].plain += selector
            } else {
                order[position].others.append(selector)
            }
        }

        mutating func flush(into writer: inout Writer) {
            for group in order {
                for selector in (group.plain.isEmpty ? [] : [group.plain]) + group.others {
                    writer.separate()
                    writer.write(group.condition)
                    writer.write(selector)
                    writer.write(HidingIndex.tail)
                }
            }
            groups.removeAll(keepingCapacity: true)
            order.removeAll(keepingCapacity: true)
        }
    }

    // MARK: - Frame conditions

    /// The rule with its `if-frame-url` / `unless-frame-url` patterns freed of the repetition at their end; nil when it has none.
    private static func withoutRepetition(_ rule: UnsafeRawBufferPointer) -> Data? {
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: rule.baseAddress!), count: rule.count, deallocator: .none)
        guard let key = data.range(of: Data(frameKey)) else { return nil }
        let rest = Data(#"([/:?#].*)?$"#.utf8), name = Data(#"[^/:]+"#.utf8)
        var out = Data(data[..<key.upperBound])
        var position = key.upperBound, changed = false, first = true
        while position < data.endIndex, data[position] == UInt8(ascii: "\"") {
            let start = position + 1
            var end = start
            while end < data.endIndex, data[end] != UInt8(ascii: "\"") { end += data[end] == UInt8(ascii: "\\") ? 2 : 1 }
            guard end < data.endIndex else { return nil }
            var patterns = [Data(data[start..<end])]
            if data[start..<end].suffix(rest.count).elementsEqual(rest) {
                let body = data[start..<(end - rest.count)]
                changed = true
                if body.suffix(name.count).elementsEqual(name) {
                    patterns = [Data(body.dropLast())]
                } else {
                    patterns = [body + Data("[/:?#]".utf8), body + Data("$".utf8)]
                }
            }
            for pattern in patterns {
                out.append(contentsOf: first ? "\"".utf8 : ",\"".utf8)
                out.append(pattern)
                out.append(UInt8(ascii: "\""))
                first = false
            }
            position = end + 1
            guard position < data.endIndex else { return nil }
            if data[position] == UInt8(ascii: ",") { position += 1 } else { break }
        }
        guard changed, position < data.endIndex, data[position] == UInt8(ascii: "]") else { return nil }
        out.append(data[position...])
        return out
    }

    // MARK: - ASCII

    /// Characters beyond ASCII as `\u` escapes (they stand inside strings only).
    static func escaped(_ json: Data) -> Data {
        guard json.contains(where: { $0 >= 0x80 }) else { return json }
        var out = Data(capacity: json.count + 8192)
        var rest = json[...]
        while let start = rest.firstIndex(where: { $0 >= 0x80 }) {
            out.append(rest[..<start])
            let end = rest[start...].firstIndex { $0 < 0x80 } ?? rest.endIndex
            for unit in String(decoding: rest[start..<end], as: UTF8.self).utf16 {
                let hex = String(unit, radix: 16)
                out.append(contentsOf: "\\u\(String(repeating: "0", count: 4 - hex.count))\(hex)".utf8)
            }
            rest = rest[end...]
        }
        out.append(rest)
        return out
    }

    /// The list being written.
    private struct Writer {
        private(set) var bytes: [UInt8] = []
        private(set) var rules = 0

        init(capacity: Int) { bytes.reserveCapacity(capacity) }
        mutating func open() { bytes.append(UInt8(ascii: "[")) }
        mutating func close() { bytes.append(UInt8(ascii: "]")) }
        mutating func separate() {
            if rules > 0 { bytes.append(UInt8(ascii: ",")) }
            rules += 1
        }
        mutating func write(_ text: StaticString) { text.withUTF8Buffer { bytes.append(contentsOf: $0) } }
        mutating func write(_ more: [UInt8]) { bytes.append(contentsOf: more) }
        mutating func write(_ more: UnsafeRawBufferPointer) { bytes.append(contentsOf: more) }
        mutating func write(_ more: Data) { bytes.append(contentsOf: more) }
    }
}

/// Selectors every WebKit accepts, so that several can share one rule: WebKit drops a rule whose
/// selector it cannot parse, and with it whatever else that rule hides.
enum SelectorShape {
    /// Whether `selector` (as it stands in JSON) is a list of compound selectors made only of tag
    /// names, `*`, `#id`, `.class` and `[name]` / `[name="value"]` (also `~= |= ^= $= *=`),
    /// with combinators between them. Names are plain ASCII; no escapes, functions or pseudo-classes.
    static func isPlain(_ selector: UnsafeRawBufferPointer) -> Bool {
        var position = 0
        let count = selector.count
        func byte(_ offset: Int = 0) -> UInt8? { position + offset < count ? selector[position + offset] : nil }
        func isLetter(_ b: UInt8) -> Bool { (b | 0x20) >= UInt8(ascii: "a") && (b | 0x20) <= UInt8(ascii: "z") }
        func isName(_ b: UInt8) -> Bool { isLetter(b) || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9")) || b == UInt8(ascii: "-") || b == UInt8(ascii: "_") }
        /// A letter or `_`, or one hyphen before it; then letters, digits, `-`, `_`.
        func name() -> Bool {
            if byte() == UInt8(ascii: "-") { position += 1 }
            guard let first = byte(), isLetter(first) || first == UInt8(ascii: "_") else { return false }
            while let b = byte(), isName(b) { position += 1 }
            return true
        }
        func spaces() { while byte() == UInt8(ascii: " ") { position += 1 } }
        func attribute() -> Bool {
            position += 1
            guard name() else { return false }
            if byte() == UInt8(ascii: "]") { position += 1; return true }
            if let b = byte(), [UInt8(ascii: "~"), UInt8(ascii: "|"), UInt8(ascii: "^"), UInt8(ascii: "$"), UInt8(ascii: "*")].contains(b) { position += 1 }
            guard byte() == UInt8(ascii: "=") else { return false }
            position += 1
            // `'value'`, or `\"value\"` as JSON writes it; a value with a backslash of its own is left alone.
            let escaped = byte() == UInt8(ascii: "\\")
            if escaped { position += 1 }
            guard let quote = byte(), quote == (escaped ? UInt8(ascii: "\"") : UInt8(ascii: "'")) else { return false }
            position += 1
            while let b = byte() {
                if b < 0x20 || b >= 0x7F { return false }
                if b == UInt8(ascii: "\\") {
                    guard escaped, byte(1) == quote else { return false }
                    position += 2
                    guard byte() == UInt8(ascii: "]") else { return false }
                    position += 1
                    return true
                }
                if !escaped, b == quote {
                    position += 1
                    guard byte() == UInt8(ascii: "]") else { return false }
                    position += 1
                    return true
                }
                position += 1
            }
            return false
        }
        func compound() -> Bool {
            var parts = 0
            if byte() == UInt8(ascii: "*") { position += 1; parts = 1 } else if let b = byte(), isLetter(b) {
                guard name() else { return false }
                parts = 1
            }
            while let b = byte() {
                if b == UInt8(ascii: "#") || b == UInt8(ascii: ".") {
                    position += 1
                    guard name() else { return false }
                } else if b == UInt8(ascii: "[") {
                    guard attribute() else { return false }
                } else { break }
                parts += 1
            }
            return parts > 0
        }
        while true {
            guard compound() else { return false }
            spaces()
            guard let b = byte() else { return true }
            if [UInt8(ascii: ">"), UInt8(ascii: "+"), UInt8(ascii: "~"), UInt8(ascii: ",")].contains(b) { position += 1; spaces() }
            // Anything else here follows a space (a descendant) or is refused by `compound`.
            else if selector[position - 1] != UInt8(ascii: " ") { return false }
        }
    }
}
