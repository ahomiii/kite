import Foundation

/// The address bar's local rows (docs/performance.md, "Address bar: ranking, bookmarks and
/// warm-up"): history hits and matching bookmarks, merged and ordered by what the user picked
/// before for the same typed prefix.
///
/// Everything here runs on the history queue, inside `HistoryStore.search`'s completion: the
/// main thread only hands over two references per keystroke (the bookmark index and the pick
/// statistics, a copy-on-write value) and turns the few results into rows, as before.
///
/// Pick statistics are `SearchPredictorStats`' prefix → candidate pairs (salted hashes, 30-day
/// half-life), which the search predictor already keeps in Performance mode for non-private,
/// non-agent windows. Nothing here writes them, and private windows never get them.
struct SuggestionRanking: Sendable {
    /// One local row, before it becomes a `Suggestion` on the main thread.
    struct Row: Sendable {
        let url: URL
        let title: String
        var visits: Int
        var lastVisit: Date?
        let bookmark: Bool
        /// Decayed picks of this page after typing this prefix (0: none, or no statistics).
        var picks: Float = 0
    }

    /// Bookmarks shown above history, at most.
    static let maxBookmarks = 2
    /// Fewer decayed picks than this don't move a row (one pick is 1, 0.5 after 30 days).
    static let minPicks: Float = 0.3

    /// Lowercased typed text, trimmed.
    let needle: String
    let bookmarks: BookmarkIndex?
    let stats: SearchPredictorStats?
    /// The statistics' clock (days since the reference date).
    let day: Float

    init(typed: String, bookmarks: BookmarkIndex?, stats: SearchPredictorStats?, now: Date = Date()) {
        needle = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.bookmarks = bookmarks
        self.stats = stats
        day = Float(now.timeIntervalSinceReferenceDate / 86_400)
    }

    /// The statistics' prefix: the first ≤ 8 characters, as `SearchFeatures.Typed.prefix`.
    var prefix: String { String(needle.prefix(8)) }

    /// Matching bookmarks first (at most `maxBookmarks`), then history without the pages a
    /// bookmark row already shows (its visits move onto that row); then, stably, rows the user
    /// picked for this prefix before go up, most picked first.
    func rank(history: [HistoryStore.Entry]) -> [Row] {
        let marks = bookmarks?.matches(needle, limit: Self.maxBookmarks) ?? []
        var rows = marks.map { Row(url: $0.url, title: $0.title, visits: 0, lastVisit: nil, bookmark: true) }
        let picks = needle.isEmpty ? nil : stats
        // A page's key costs ~2 µs: made once per row, and only when something reads it.
        guard !marks.isEmpty || picks != nil else {
            return history.map { Row(url: $0.url, title: $0.title, visits: $0.visits, lastVisit: $0.lastVisit, bookmark: false) }
        }
        var keys = rows.map { SearchFeatures.urlKey($0.url) }
        for entry in history {
            let key = SearchFeatures.urlKey(entry.url)
            if let index = keys.prefix(marks.count).firstIndex(of: key) {
                rows[index].visits = entry.visits
                rows[index].lastVisit = entry.lastVisit
                continue
            }
            rows.append(Row(url: entry.url, title: entry.title, visits: entry.visits, lastVisit: entry.lastVisit, bookmark: false))
            keys.append(key)
        }
        guard let stats = picks, !rows.isEmpty else { return rows }
        let prefix = prefix
        for index in rows.indices {
            let picks = stats.values(stats.key(.pair, prefix, keys[index]), day: day)[0]
            rows[index].picks = picks >= Self.minPicks ? picks : 0
        }
        guard rows.contains(where: { $0.picks > 0 }) else { return rows }
        return rows.enumerated()
            .sorted { $0.element.picks != $1.element.picks ? $0.element.picks > $1.element.picks : $0.offset < $1.offset }
            .map(\.element)
    }
}

/// Text as `BookmarkIndex` and `TabSearch` compare it: one `UInt16` per character, lowercased,
/// the top bit set on letters and numbers.
///
/// `String`'s own searches compare characters using Unicode equivalence: microseconds per title.
/// For "plain" characters (printable ASCII, Latin letters up to U+02FF, and the dashes, quotes
/// and dots titles use) each scalar is a character of its own and equals only itself, so
/// comparing units gives the same answers. Texts with any other character (emoji, combining
/// marks, other scripts, controls) are not plain: callers compare those as strings.
enum PlainText {
    static let wordBit: UInt16 = 0x8000
    /// Never in a plain text: stands for a typed character that can't match one.
    static let unmatchable: UInt16 = 0x7FFF
    private static let punctuation = 0x2010

    /// Units of U+0000…U+02FF, then of U+2010…U+203F; 0: not plain.
    private static let table: [UInt16] = (Array(0..<0x300) + Array(punctuation..<0x2040)).map { value in
        guard plain(value) else { return 0 }
        let lower = Unicode.Scalar(UInt16(value))!.properties.lowercaseMapping.unicodeScalars
        guard lower.count == 1, let scalar = lower.first, plain(Int(scalar.value)) else { return 0 }
        let character = Character(scalar)
        return UInt16(scalar.value) | (character.isLetter || character.isNumber ? wordBit : 0)
    }

    private static func plain(_ value: Int) -> Bool {
        switch value {
        case 0x20..<0x7F, 0xA0..<0xAD, 0xAE..<0x300, 0x2010..<0x2028, 0x2030..<0x2040: return true
        default: return false
        }
    }

    /// Writes the units of `text`, lowercased, at the start of `out` (which has room for its
    /// UTF-8 length) and returns their count; nil: not plain.
    static func write(_ text: String, to out: UnsafeMutableBufferPointer<UInt16>) -> Int? {
        var text = text
        return text.withUTF8 { bytes in
            table.withUnsafeBufferPointer { table in
                var count = 0, i = 0
                while i < bytes.count {
                    let byte = Int(bytes[i])
                    var slot = byte
                    i += 1
                    if byte >= 0x80 {
                        if byte < 0xCC {   // two bytes, up to U+02FF
                            slot = (byte & 0x1F) << 6 | Int(bytes[i] & 0x3F)
                            i += 1
                        } else if byte == 0xE2, bytes[i] == 0x80, bytes[i + 1] >= 0x90 {
                            slot = 0x300 + Int(bytes[i + 1]) - 0x90
                            i += 2
                        } else {
                            return nil
                        }
                    }
                    let unit = table[slot]
                    if unit == 0 { return nil }
                    out[count] = unit
                    count += 1
                }
                return count
            }
        }
    }

    /// Typed text, one unit per character as it is (not lowercased), any character allowed:
    /// what can't equal a plain text's character becomes `unmatchable`.
    static func typed<S: StringProtocol>(_ text: S) -> [UInt16] {
        text.map { character in
            // Match composed and decomposed accents ("e" + U+0301 and "é").
            let scalars = character.isASCII ? String(character).unicodeScalars
                : String(character).precomposedStringWithCanonicalMapping.unicodeScalars
            guard scalars.count == 1, let value = scalars.first.map({ Int($0.value) }), plain(value) else { return unmatchable }
            let unit = table[value < 0x300 ? value : 0x300 + value - punctuation]
            return Int(unit & ~wordBit) == value ? unit : unmatchable
        }
    }

    @inline(__always)
    static func matches(_ text: UnsafeBufferPointer<UInt16>, at start: Int, _ other: [UInt16]) -> Bool {
        guard text.count - start >= other.count else { return false }
        var i = 0
        while i < other.count {
            if text[start + i] != other[i] { return false }
            i += 1
        }
        return true
    }

    /// `other` anywhere in `text`; an empty one isn't (as `String.contains`).
    static func contains(_ text: UnsafeBufferPointer<UInt16>, _ other: [UInt16]) -> Bool {
        guard let first = other.first, text.count >= other.count else { return false }
        for start in 0...(text.count - other.count) where text[start] == first && matches(text, at: start, other) { return true }
        return false
    }

    /// A word of `text` (a run of letters and numbers) starts with `term`.
    static func hasWord(_ text: UnsafeBufferPointer<UInt16>, startingWith term: [UInt16]) -> Bool {
        guard let first = term.first else { return false }
        var previous: UInt16 = 0
        for start in 0..<text.count {
            let unit = text[start]
            if unit == first, unit & wordBit != 0, previous & wordBit == 0, matches(text, at: start, term) {
                // A word ends at its first other character, also when the term goes on past it.
                return term.allSatisfy { $0 & wordBit != 0 }
            }
            previous = unit
        }
        return false
    }
}

/// Every http(s) bookmark as the bar matches it, built once per change of the bookmarks
/// (`BookmarkSuggestions`). Everything but keeping the list is done on first use, on the
/// history queue or during the bar's warm-up.
final class BookmarkIndex: @unchecked Sendable {
    struct Item {
        let url: URL
        let title: String
    }

    /// Where one bookmark's two texts are in `Built.text`.
    private struct Entry {
        let item: Int32
        let display: Int32
        let title: Int32
        let end: Int32
        /// `Built.bit` of every word start and of both texts' first characters: most bookmarks
        /// are passed over on this alone.
        let starts: UInt64
    }

    /// A bookmark whose texts aren't `PlainText`, compared as strings.
    private struct Other {
        let display: String
        let lowerTitle: String
        let words: [Substring]
    }

    private struct Built {
        /// For each http(s) bookmark: the URL without scheme and "www.", then the title.
        var text: [UInt16] = []
        var entries: [Entry] = []
        /// By position in `entries`; those have no text and all bits set.
        var others: [Int: Other] = [:]

        @inline(__always)
        static func bit(_ unit: UInt16) -> UInt64 {
            let value = UInt64(unit & ~PlainText.wordBit)
            return 1 << ((value + (value >> 5) << 4) & 63)   // a–z and 0–9 each have their own
        }
    }

    private let source: [(title: String, url: URL)]
    private let lock = NSLock()
    private var built: Built?

    init(_ source: [(title: String, url: URL)]) { self.source = source }

    var count: Int { index.entries.count }

    /// Build while the bar opens. A concurrent first query shares the same index lock.
    func prepare() {
        guard !source.isEmpty else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in _ = self?.index }
    }

    private var index: Built {
        lock.lock()
        defer { lock.unlock() }
        if let built { return built }
        var made = Built()
        made.entries.reserveCapacity(source.count)
        for (position, entry) in source.enumerated() where ["http", "https"].contains(entry.url.scheme?.lowercased() ?? "") {
            Self.add(entry, at: position, to: &made)
        }
        built = made
        return made
    }

    private static let schemes = ["https://", "http://"].map(PlainText.typed)
    private static let www = PlainText.typed("www.")
    private static let slash = PlainText.typed("/")[0]

    private static func add(_ source: (title: String, url: URL), at position: Int, to built: inout Built) {
        let address = source.url.absoluteString
        let plain = withUnsafeTemporaryAllocation(of: UInt16.self, capacity: address.utf8.count + source.title.utf8.count) { buffer -> Bool in
            guard var end = PlainText.write(address, to: buffer),
                  let titleCount = PlainText.write(source.title, to: UnsafeMutableBufferPointer(rebasing: buffer[end...])) else { return false }
            let text = UnsafeBufferPointer(buffer), titleStart = end
            // Only inspect the URL. The next units belong to the title, even for a one-letter host.
            let url = UnsafeBufferPointer(rebasing: text[..<end])
            var start = 0
            for scheme in schemes where PlainText.matches(url, at: 0, scheme) { start = scheme.count; break }
            if PlainText.matches(url, at: start, www) { start += www.count }
            if end > start, text[end - 1] == slash { end -= 1 }

            var starts: UInt64 = 0
            let first = built.text.count
            for part in [start..<end, titleStart..<(titleStart + titleCount)] where !part.isEmpty {
                starts |= Built.bit(text[part.lowerBound])
                var previous: UInt16 = 0
                for i in part {
                    let unit = text[i]
                    if unit & PlainText.wordBit != 0, previous & PlainText.wordBit == 0 { starts |= Built.bit(unit) }
                    previous = unit
                }
                built.text.append(contentsOf: text[part])
            }
            built.entries.append(Entry(item: Int32(position), display: Int32(first), title: Int32(first + end - start),
                                       end: Int32(built.text.count), starts: starts))
            return true
        }
        guard !plain else { return }

        var display = Substring(address.lowercased())
        for scheme in ["https://", "http://"] where display.hasPrefix(scheme) { display = display.dropFirst(scheme.count); break }
        if display.hasPrefix("www.") { display = display.dropFirst(4) }
        if display.hasSuffix("/") { display = display.dropLast() }
        let lowerTitle = source.title.lowercased()
        let split: (Character) -> Bool = { !$0.isLetter && !$0.isNumber }
        built.others[built.entries.count] = Other(display: String(display), lowerTitle: lowerTitle,
                                                  words: lowerTitle.split(whereSeparator: split) + display.split(whereSeparator: split))
        built.entries.append(Entry(item: Int32(position), display: 0, title: 0, end: 0, starts: .max))
    }

    /// Up to `limit` bookmarks for `needle` (lowercased), best first: the URL or the title
    /// starting with the whole text, then every typed word starting a word of the title or URL
    /// (two characters at least: one letter alone matches only the start). Ties keep the bar's
    /// order.
    func matches(_ needle: String, limit: Int) -> [Item] {
        guard !needle.isEmpty, limit > 0, !source.isEmpty else { return [] }
        let terms = needle.split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return [] }
        let typed = PlainText.typed(needle), typedTerms = terms.map(PlainText.typed)
        let needleBit = Built.bit(typed[0]), termBits = typedTerms.reduce(0) { $0 | Built.bit($1[0]) }
        // A term with anything but letters and numbers starts no word.
        let canBeWeak = typed.count >= 2 && typedTerms.allSatisfy { $0.allSatisfy { $0 & PlainText.wordBit != 0 } }
        let index = index
        var strong: [Int32] = [], weak: [Int32] = []
        index.text.withUnsafeBufferPointer { text in
            for (position, entry) in index.entries.enumerated() {
                if entry.starts == .max, let other = index.others[position] {
                    if other.display.hasPrefix(needle) || other.lowerTitle.hasPrefix(needle) {
                        strong.append(entry.item)
                        if strong.count >= limit { break }
                    } else if weak.count < limit, typed.count >= 2,
                              terms.allSatisfy({ term in other.words.contains { $0.hasPrefix(term) } }) {
                        weak.append(entry.item)
                    }
                    continue
                }
                let wantsWeak = canBeWeak && weak.count < limit && entry.starts & termBits == termBits
                guard wantsWeak || entry.starts & needleBit != 0 else { continue }
                let display = UnsafeBufferPointer(rebasing: text[Int(entry.display)..<Int(entry.title)])
                let title = UnsafeBufferPointer(rebasing: text[Int(entry.title)..<Int(entry.end)])
                if PlainText.matches(display, at: 0, typed) || PlainText.matches(title, at: 0, typed) {
                    strong.append(entry.item)
                    if strong.count >= limit { break }
                } else if wantsWeak, typedTerms.allSatisfy({
                    PlainText.hasWord(title, startingWith: $0) || PlainText.hasWord(display, startingWith: $0)
                }) {
                    weak.append(entry.item)
                }
            }
        }
        return (strong + weak).prefix(limit).map { Item(url: source[Int($0)].url, title: source[Int($0)].title) }
    }
}

/// The current `BookmarkIndex`: made from `BookmarkStore` when first asked after a change
/// (a walk of the tree, ~µs per bookmark), on the main thread, usually when a bar opens.
@MainActor
enum BookmarkSuggestions {
    private static var index: BookmarkIndex?
    private static let owner = NSObject()
    private static var observing = false

    static var current: BookmarkIndex {
        if let index { return index }
        if !observing {
            observing = true
            BookmarkStore.shared.observe(owner) { MainActor.assumeIsolated { index = nil } }
        }
        let made = BookmarkIndex(BookmarkStore.shared.all().compactMap { node in node.url.map { (node.title, $0) } })
        index = made
        made.prepare()
        return made
    }
}
