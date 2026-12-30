import Foundation

/// Rewrites the request rules of a list, just before WebKit compiles it, into fewer state machines
/// that decide exactly the same.
///
/// WebKit makes a state machine of its own for every pattern that ends its wildcards differently, and
/// walks each request's address through all of them: 1,614 for the wildcard list, 87 % of what the
/// lists cost a request (measured). Two things are done about the ones tied to a host:
///
/// 1. **Rules another rule covers.** `||name.*^` arrives as `name\..*[/:&?]` and `name\..*$`. WebKit
///    reads the second as `name\.`, which says yes to whatever the first does: the first goes.
/// 2. **One machine for many hosts.** Blocks (or exceptions, between the same two blocks) with the same
///    conditions become one rule that says yes when any of them does. WebKit's patterns have no `|`, so
///    it is written as a repetition of optional parts:
///
///        ^http(s):/ ( (/host1…path1 /*)? (/host2…path2 /*)? … )* [^/]
///
///    After `https:/` the next character is always `/`, so the last part can't follow zero parts: at
///    least one rule matched in full. What comes after that match changes nothing, it was a match
///    already. (`[^/]` also takes the end of the address; `\x7f`, never in an address, is left out so
///    that WebKit writes it as a range: its shorter form for "any other character" stops at the end.)
///
/// The joined machine stays as small as its parts together only if no two of them can be under way at
/// once. So a rule takes part when its host is complete before its first wildcard, two rules for the
/// same host never share a machine (`collide`), and each wildcard part ends at the first place its text
/// occurs, in a form that leaves nothing running behind it (`first`).
///
/// Equal for every `http`, `https`, `ws` and `wss` address (the only ones with a host these rules
/// name), but for one thing a rule says yes to by mistake: a host in the user name of another
/// (`https://ads.com&x@example.com/`).
public enum HostUnions {
    public struct Result: Sendable {
        public var json: Data
        /// Rules left out because another covers them.
        public var covered = 0
        /// Rules joined, and into how many.
        public var joined = 0, unions = 0
    }

    /// Rules per machine. More save little and the compiler's time grows with the square.
    static let mostRules = 24

    static let hostStart = #"^[^:]+://+([^:/]+\.)?"#
    private static let hostStartBytes = Array(hostStart.utf8)

    public static func rewrite(_ json: Data) throws -> Result {
        guard json.range(of: Data(#"://+([^:/]+\\.)?"#.utf8)) != nil else { return Result(json: json) }
        let entries = try RuleBuilder.splitEntries(json)
        var rules: [Rule] = []
        rules.reserveCapacity(entries.count)
        json.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            // An exception undoes the rules before it and a redirect wins over the blocks after it, so rules only
            // trade places (or stand in for each other) inside a run of one kind.
            var run = 0, last = Kind.other
            for entry in entries {
                let range = (entry.lowerBound - json.startIndex)..<(entry.upperBound - json.startIndex)
                var rule = Rule(UnsafeRawBufferPointer(rebasing: bytes[range]), at: range.lowerBound)
                let kind = rule.kind == .hiding ? .block : rule.kind
                if kind != last { run += 1; last = kind }
                rule.run = run
                rules.append(rule)
            }
        }
        var result = Result(json: json)
        let covered = coveredRules(rules)
        result.covered = covered.count

        var groups: [Group: [Int]] = [:]
        for index in rules.indices where !covered.contains(index) {
            guard let rest = rules[index].rest, rules[index].joins, rules[index].filter.hasPrefix(hostStart) else { continue }
            groups[Group(run: rules[index].run, rest: rest), default: []].append(index)
        }
        var replaced: [Int: [Data]] = [:], gone = covered
        for (group, members) in groups where members.count > 1 {
            let parts = members.compactMap { index in HostRule(rules[index].filter).map { (index, $0) } }
            guard parts.count > 1 else { continue }
            var written: [Data] = [], place = Int.max
            for lane in lanes(parts.map(\.1)) {
                for start in stride(from: 0, to: lane.count, by: mostRules) {
                    let chunk = lane[start..<min(start + mostRules, lane.count)]
                    guard chunk.count > 1 else { continue }
                    written.append(group.rest.with(filter: union(chunk.map { parts[$0].1.text })))
                    for position in chunk { gone.insert(parts[position].0); place = min(place, parts[position].0) }
                    result.joined += chunk.count
                    result.unions += 1
                }
            }
            if !written.isEmpty { replaced[place, default: []] += written }
        }
        guard !gone.isEmpty else { return result }
        var output = Data(capacity: json.count + json.count / 16)
        output.append(UInt8(ascii: "["))
        func write(_ rule: Data) {
            if output.count > 1 { output.append(UInt8(ascii: ",")) }
            output.append(rule)
        }
        for index in entries.indices {
            replaced[index]?.sorted { $0.lexicographicallyPrecedes($1) }.forEach(write)
            if !gone.contains(index) { write(json[entries[index]]) }
        }
        output.append(UInt8(ascii: "]"))
        result.json = output
        return result
    }

    static func union(_ parts: [String]) -> String {
        "^[hw][ts]*p?s?:/(" + parts.map { "(\($0)/*)?" }.joined() + #")*[\x00-.0-\x7e]"#
    }

    // MARK: - Rules

    private enum Kind { case block, exception, hiding, other }

    /// A rule's text without its `url-filter`'s value: the same in two rules that differ in nothing else.
    private struct Rest: Hashable {
        var before: Data, after: Data
        func with(filter: String) -> Data {
            before + Data(filter.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").utf8) + after
        }
    }

    private struct Group: Hashable { var run: Int, rest: Rest }

    private struct Rule {
        var kind = Kind.other
        var run = 0
        /// Both only for blocks and exceptions whose pattern is plain enough to read.
        var filter = ""
        var rest: Rest?
        /// Not for a case-sensitive pattern: the joined one is written without regard to case.
        var joins = false
        /// Tied to a host and without a wildcard behind it (most rules): the pattern is already as `Term.simplified` writes it.
        var isLiteral = false

        private static let block = Array(#""type":"block""#.utf8), exception = Array(#""type":"ignore-previous-rules""#.utf8)
        private static let hiding = Array(#""type":"css-display-none""#.utf8)
        private static let key = Array(#""url-filter":""#.utf8), sensitive = Array(#""url-filter-is-case-sensitive""#.utf8)

        init(_ bytes: UnsafeRawBufferPointer, at offset: Int) {
            func find(_ needle: [UInt8]) -> Int? {
                needle.withUnsafeBytes { memmem(bytes.baseAddress!, bytes.count, $0.baseAddress!, $0.count) }
                    .map { UnsafeRawPointer($0) - bytes.baseAddress! }
            }
            if find(Self.hiding) != nil { kind = .hiding; return }
            if find(Self.block) != nil { kind = .block } else if find(Self.exception) != nil { kind = .exception } else { return }
            guard let found = find(Self.key) else { return }
            let start = found + Self.key.count
            var text: [UInt8] = [], end = start
            while end < bytes.count, bytes[end] != UInt8(ascii: "\"") {
                if bytes[end] == UInt8(ascii: "\\") {
                    end += 1
                    // `\\`, `\/`, `\"`; anything else (`\u…`) is left alone.
                    guard end < bytes.count, [UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "\"")].contains(bytes[end]) else { return }
                }
                guard bytes[end] < 0x80 else { return }
                text.append(bytes[end])
                end += 1
            }
            guard end < bytes.count else { return }
            filter = String(decoding: text, as: UTF8.self)
            rest = Rest(before: Data(bytes[..<start]), after: Data(bytes[end...]))
            isLiteral = text.starts(with: HostUnions.hostStartBytes)
                && !text[HostUnions.hostStartBytes.count...].contains { $0 == UInt8(ascii: "*") || $0 == UInt8(ascii: "+") || $0 == UInt8(ascii: "?") }
            joins = !isLiteral && find(Self.sensitive) == nil
        }
    }

    // MARK: - Covered rules

    /// Rules with a wildcard that begin like another rule of the same run and conditions, which so says yes whenever they do.
    private static func coveredRules(_ rules: [Rule]) -> Set<Int> {
        struct Pattern: Hashable { var group: Group, text: String }
        var beginnings: [Int: [Pattern]] = [:], wanted = Set<Pattern>()
        for (index, rule) in rules.enumerated() {
            guard !rule.isLiteral, let rest = rule.rest, let terms = Term.simplified(rule.filter) else { continue }
            let fixed = rule.filter.hasPrefix(hostStart) ? Term.hostTerms : 1
            guard terms.dropFirst(fixed).contains(where: \.isRepeated) else { continue }
            let group = Group(run: rule.run, rest: rest)
            var patterns: [Pattern] = []
            for count in stride(from: terms.count - 1, through: fixed + 1, by: -1) where !terms[count - 1].canBeEmpty {
                patterns.append(Pattern(group: group, text: Term.text(terms[..<count])))
            }
            beginnings[index] = patterns
            wanted.formUnion(patterns)
        }
        guard !wanted.isEmpty else { return [] }
        var present = Set<Pattern>()
        for rule in rules {
            guard let rest = rule.rest, let text = rule.isLiteral ? rule.filter : Term.simplified(rule.filter).map({ Term.text($0[...]) }) else { continue }
            let pattern = Pattern(group: Group(run: rule.run, rest: rest), text: text)
            if wanted.contains(pattern) { present.insert(pattern) }
        }
        return Set(beginnings.filter { $0.value.contains(where: present.contains) }.keys)
    }

    /// One character, class or group of a pattern with its `*`, `+` or `?`.
    struct Term: Equatable {
        var text: String
        var isRepeated: Bool
        var canBeEmpty: Bool { isRepeated && !text.hasSuffix("+") }

        /// How many terms `hostStart` has, with the mark for a pattern tied to the address's start.
        static let hostTerms = 6

        /// The terms as WebKit keeps them: `^` (or `.*`) first, no `.*$` and nothing that can be empty at the end.
        static func simplified(_ pattern: String) -> [Term]? {
            guard var terms = split(pattern[...]) else { return nil }
            if terms.first?.text == "^" { terms.removeFirst(); terms.insert(Term(text: "^", isRepeated: false), at: 0) } else {
                while terms.first?.text == ".*" { terms.removeFirst() }
                terms.insert(Term(text: ".*", isRepeated: true), at: 0)
            }
            if terms.count > 2, terms.last?.text == "$", terms[terms.count - 2].text == ".*" { terms.removeLast(2) }
            while terms.count > 1, terms.last!.canBeEmpty { terms.removeLast() }
            return terms.count > 1 ? terms : nil
        }

        static func text(_ terms: ArraySlice<Term>) -> String { terms.map(\.text).joined() }

        static func split(_ pattern: Substring) -> [Term]? {
            var terms: [Term] = []
            let characters = Array(pattern.utf8)
            var position = 0
            while position < characters.count {
                let start = position
                switch characters[position] {
                case UInt8(ascii: "\\"): position += 2
                case UInt8(ascii: "["):
                    position += 1
                    while position < characters.count, characters[position] != UInt8(ascii: "]") { position += characters[position] == UInt8(ascii: "\\") ? 2 : 1 }
                    position += 1
                case UInt8(ascii: "("):
                    var depth = 0
                    repeat {
                        switch characters[position] {
                        case UInt8(ascii: "\\"): position += 1
                        case UInt8(ascii: "["):
                            while position < characters.count, characters[position] != UInt8(ascii: "]") { position += characters[position] == UInt8(ascii: "\\") ? 2 : 1 }
                        case UInt8(ascii: "("): depth += 1
                        case UInt8(ascii: ")"): depth -= 1
                        default: break
                        }
                        position += 1
                    } while depth > 0 && position < characters.count
                    if depth > 0 { return nil }
                default: position += 1
                }
                guard position <= characters.count else { return nil }
                let repeated = position < characters.count && [UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "?")].contains(characters[position])
                if repeated { position += 1 }
                terms.append(Term(text: String(decoding: characters[start..<position], as: UTF8.self), isRepeated: repeated))
            }
            return terms
        }
    }

    // MARK: - Characters

    /// A set of the 128 ASCII characters. Both cases of a letter are in it or neither is.
    struct Characters: Equatable {
        var low: UInt64 = 0, high: UInt64 = 0
        static let all = Characters(low: ~0, high: ~0)
        static let hostEnd = Characters(":/"), separators = Characters("/:?&")

        init(low: UInt64, high: UInt64) { self.low = low; self.high = high }
        init(_ text: StaticString) {
            text.withUTF8Buffer { for byte in $0 { insert(byte) } }
        }

        var isEmpty: Bool { low | high == 0 }
        func contains(_ character: UInt8) -> Bool { (character < 64 ? low >> character : high >> (character - 64)) & 1 == 1 }
        mutating func insert(_ character: UInt8) {
            if character < 64 { low |= 1 << character } else { high |= 1 << (character - 64) }
        }
        func intersection(_ other: Characters) -> Characters { Characters(low: low & other.low, high: high & other.high) }
        func subtracting(_ other: Characters) -> Characters { Characters(low: low & ~other.low, high: high & ~other.high) }
        func meets(_ other: Characters) -> Bool { !intersection(other).isEmpty }
        func isSubset(of other: Characters) -> Bool { subtracting(other).isEmpty }

        /// A term that is one character, escaped or not, `.` or a class; nil for anything else.
        init?(term: String) {
            let text = Array(term.utf8)
            func character(_ position: inout Int) -> UInt8? {
                guard position < text.count else { return nil }
                if text[position] == UInt8(ascii: "\\") {
                    position += 1
                    guard position < text.count else { return nil }
                    let letter = text[position] | 0x20
                    // `\d`, `\x41`, `\1`: none of them is the character itself.
                    if (letter >= UInt8(ascii: "a") && letter <= UInt8(ascii: "z")) || (text[position] >= UInt8(ascii: "0") && text[position] <= UInt8(ascii: "9")) { return nil }
                }
                position += 1
                return text[position - 1]
            }
            self.init(low: 0, high: 0)
            var position = 0
            func add(_ first: UInt8, _ last: UInt8, to set: inout Characters) {
                guard first <= last else { return }
                for byte in first...last {
                    set.insert(byte)
                    let folded = byte | 0x20
                    if folded >= UInt8(ascii: "a"), folded <= UInt8(ascii: "z") { set.insert(folded); set.insert(folded & ~0x20) }
                }
            }
            switch text.first {
            case nil, UInt8(ascii: "("), UInt8(ascii: "^"), UInt8(ascii: "$"), UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "?"), UInt8(ascii: "|"): return nil
            case UInt8(ascii: ".") where text.count == 1: self = .all
            case UInt8(ascii: "["):
                guard text.count > 2, text.last == UInt8(ascii: "]") else { return nil }
                position = 1
                let inverted = text[1] == UInt8(ascii: "^")
                if inverted { position = 2 }
                while position < text.count - 1 {
                    guard let first = character(&position), first < 0x80 else { return nil }
                    if position < text.count - 2, text[position] == UInt8(ascii: "-") {
                        position += 1
                        guard let last = character(&position), last < 0x80 else { return nil }
                        add(first, last, to: &self)
                    } else {
                        add(first, first, to: &self)
                    }
                }
                guard position == text.count - 1 else { return nil }
                if inverted { self = Characters.all.subtracting(self) }
            default:
                guard let only = character(&position), only < 0x80, position == text.count else { return nil }
                add(only, only, to: &self)
            }
            if isEmpty { return nil }
        }

        /// As a pattern writes it.
        var pattern: String {
            if self == .all { return "." }
            // One character, or a letter in both cases.
            let last = UInt8(high == 0 ? 63 - low.leadingZeroBitCount : 127 - high.leadingZeroBitCount)
            if count == 1 || (count == 2 && last >= UInt8(ascii: "a") && contains(last & ~0x20)) { return Self.escaped(last) }
            let written = ranges
            func text(_ ranges: [ClosedRange<UInt8>]) -> String {
                ranges.map { $0.count == 1 ? Self.escaped($0.lowerBound) : Self.escaped($0.lowerBound) + ($0.count == 2 ? "" : "-") + Self.escaped($0.upperBound) }.joined()
            }
            let others = Characters.all.subtracting(self)
            return others.count < count ? "[^\(text(others.ranges))]" : "[\(text(written))]"
        }

        private var count: Int { low.nonzeroBitCount + high.nonzeroBitCount }
        /// Without the capitals: the pattern doesn't look at case.
        private var ranges: [ClosedRange<UInt8>] {
            var ranges: [ClosedRange<UInt8>] = []
            for character in UInt8(0)..<128 where contains(character) && !(character >= UInt8(ascii: "A") && character <= UInt8(ascii: "Z")) {
                if let last = ranges.last, last.upperBound + 1 == character { ranges[ranges.count - 1] = last.lowerBound...character } else { ranges.append(character...character) }
            }
            return ranges
        }
        private static func escaped(_ character: UInt8) -> String { escapes[Int(character)] }
        private static let escapes: [String] = (UInt8(0)..<128).map { character in
            if character < 33 || character == 127 { return #"\x"# + String(character >> 4, radix: 16) + String(character & 15, radix: 16) }
            let text = String(UnicodeScalar(character))
            return #"\^$.*+?()[]{}|/-"#.contains(text) ? "\\" + text : text
        }
    }

    // MARK: - One rule

    /// `||host/path*more*more`, taken apart.
    struct HostRule {
        /// The host's characters, and what follows it up to the first wildcard.
        var host: [Characters] = [], path: [Characters] = []
        /// The rule as a part of a union.
        var text: String

        init?(_ filter: String) {
            guard filter.hasPrefix(hostStart), var terms = Term.split(filter.dropFirst(hostStart.count)) else { return nil }
            while let last = terms.last, last.canBeEmpty { terms.removeLast() }
            var pieces: [[Characters]] = [[]]
            for term in terms {
                if term.text == ".*" { pieces.append([]); continue }
                guard !term.isRepeated, let characters = Characters(term: term.text) else { return nil }
                pieces[pieces.count - 1].append(characters)
            }
            // The host must be over before the first wildcard, or another rule's could still be read behind it.
            guard pieces.count > 1, let end = pieces[0].firstIndex(where: { $0.meets(.hostEnd) }), end > 0,
                  pieces[0][end].isSubset(of: .separators) else { return nil }
            // After a host there is a port or a path; `&` and `?` can't stand there.
            pieces[0][end] = pieces[0][end].intersection(.hostEnd)
            host = Array(pieces[0][..<end])
            path = Array(pieces[0][end...])
            text = #"/+([^:/]+\.)?"# + pieces[0].map(\.pattern).joined()
            for piece in pieces.dropFirst() where !piece.isEmpty {
                guard let reached = HostUnions.first(piece) else { return nil }
                text += reached
            }
        }

        /// Whether one address can be past the host of both rules at once.
        func collides(with other: HostRule) -> Bool {
            let (short, long) = host.count <= other.host.count ? (self, other) : (other, self)
            guard zip(short.host.reversed(), long.host.reversed()).allSatisfy({ $0.meets($1) }) else { return false }
            if long.host.count > short.host.count, !long.host[long.host.count - short.host.count - 1].contains(UInt8(ascii: ".")) { return false }
            return zip(path, other.path).allSatisfy { $0.meets($1) }
        }
    }

    /// Splits rules into lists in which no two collide.
    private static func lanes(_ rules: [HostRule]) -> [[Int]] {
        struct Lane { var all: [Int] = [], byEnd: [[UInt64]: [Int]] = [:], other: [Int] = [] }
        /// Hosts that end in other characters can't collide; short ones and classes are compared with all.
        func end(_ rule: HostRule) -> [UInt64]? {
            let last = rule.host.suffix(6)
            guard last.count == 6, last.allSatisfy({ $0.low.nonzeroBitCount + $0.high.nonzeroBitCount <= 2 && !($0.low.nonzeroBitCount == 2) }) else { return nil }
            return last.flatMap { [$0.low, $0.high] }
        }
        var lanes: [Lane] = []
        for (index, rule) in rules.enumerated() {
            let key = end(rule)
            let free = lanes.firstIndex { lane in
                let near = key.map { (lane.byEnd[$0] ?? []) + lane.other } ?? lane.all
                return !near.contains { rule.collides(with: rules[$0]) }
            }
            let position = free ?? lanes.count
            if free == nil { lanes.append(Lane()) }
            lanes[position].all.append(index)
            if let key { lanes[position].byEnd[key, default: []].append(index) } else { lanes[position].other.append(index) }
        }
        return lanes.map(\.all)
    }

    /// A pattern for the shortest texts that end in `text`: `.*text` up to the first place it occurs. Written so that every
    /// text can be read in one way only: when it is complete, no other reading of it goes on. nil when its first character
    /// comes back in it in a way that can't be written like that.
    static func first(_ text: [Characters]) -> String? {
        let count = text.count, start = text[0], skip = Characters.all.subtracting(start)
        guard !skip.isEmpty else { return nil }
        func written(_ characters: some Sequence<Characters>) -> String { characters.map(\.pattern).joined() }
        let skipped = skip.pattern + "*"
        if count == 1 { return skipped + start.pattern }
        if text[count - 1].meets(start), !start.isSubset(of: text[count - 1]) { return nil }
        let again = (1..<(count - 1)).filter { text[$0].meets(start) }
        guard again.allSatisfy({ text[$0] == start }) else { return nil }
        var detours = ""
        /// `head`, then a character that none of `next` (the sets that would go on) has, and the rest up to the next `start`.
        func detour(_ head: String, _ next: [Characters]) {
            var other = skip
            for characters in next { other = other.subtracting(characters) }
            if next.contains(where: { $0.meets(start) }) {
                if !other.isEmpty { detours += "(\(head)\(other.pattern)\(skipped))?" }
            } else if !other.isEmpty {
                detours += "(\(head)(\(other.pattern)\(skipped))?)?"
            } else {
                detours += "(\(head))?"
            }
        }
        if again.isEmpty {
            for length in 1..<count { detour(written(text[..<length]), [text[length]]) }
            return skipped + "(\(detours))*" + written(text)
        }
        // `/a/b`: after `/a` a `/` may begin the text anew or go on in it.
        guard again.count == 1, !text[count - 1].meets(start) else { return nil }
        let back = again[0], inner = Array(text[1..<back]), outer = Array(text[(back + 1)...]), token = written(text[..<back])
        for length in 0...inner.count { detour(written(text[..<(1 + length)]), [length < inner.count ? inner[length] : start]) }
        var same = 0
        while same < inner.count, same < outer.count, inner[same] == outer[same] { same += 1 }
        if same < inner.count, same < outer.count, inner[same].meets(outer[same]) { return nil }
        let within = same == outer.count   // the text is complete before its first part could repeat
        let repeated = within ? token : "(\(token))+"
        for length in 0...same where length < outer.count {
            detour(repeated + written([start] + outer[..<length]), [outer[length], length < inner.count ? inner[length] : start])
        }
        if !within {
            for length in (same + 1)..<max(same + 1, inner.count + 1) {
                detour(repeated + written([start] + inner[..<length]), [length < inner.count ? inner[length] : start])
            }
        }
        for length in (same + 1)..<max(same + 1, outer.count) { detour(repeated + written([start] + outer[..<length]), [outer[length]]) }
        return skipped + "(\(detours))*" + (within ? "" : "(\(token))*") + written(text)
    }
}
