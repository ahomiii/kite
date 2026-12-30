import Foundation

/// When a keystroke happened, as the features see it (19–21) and as the statistics bucket it
/// (17, 18). `day` is days since the reference date: the statistics' decay clock.
struct SearchTime: Sendable {
    /// Hour of the day with its fraction (13.5 = 13:30).
    let hour: Double
    /// 3-hour block of the day, 0…7.
    let block: Int
    let weekend: Bool
    let day: Float

    init(_ date: Date, calendar: Calendar = .current) {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        hour = Double(parts.hour ?? 0) + Double(parts.minute ?? 0) / 60
        block = min(max((parts.hour ?? 0) / 3, 0), SearchPredictorStats.blocks - 1)
        weekend = calendar.isDateInWeekend(date)
        day = Float(date.timeIntervalSinceReferenceDate / 86_400)
    }
}

/// Net A's input (docs/predictive-preload.md, "Net A: search ranker"; docs/predict-nets/
/// net-a-search.md, schema version 2): the address bar's rows turned into candidates, their 29
/// features, and the rule scorer. Everything here is a pure function of its arguments (the
/// session state of features 26–28 travels on the candidates), so the self-test checks each
/// feature on hand-built candidates. `fill`, `rules` and the key helpers are nonisolated: the
/// pretraining (`SearchPretrain`) runs them on the predictor's I/O queue.
@MainActor
enum SearchFeatures {
    /// Features per candidate (Net A's input width; the schema version is `SearchNet.schemaVersion`).
    nonisolated static let count = 29

    // MARK: Typed text

    struct Typed: Sendable {
        /// Trimmed and lowercased.
        let text: String
        /// `text` without "http(s)://" and "www.": what a host or URL is compared with.
        let bare: String
        /// What a search candidate is compared with: the query of a keyword search (":g cats" →
        /// "cats"), else `text`.
        let query: String
        /// Characters of `text`.
        let length: Int
        /// The first ≤ 8 characters of `text`: the statistics' prefix (features 15, 16).
        let prefix: String
        /// URLFixup reads a URL. A keyword search is a search.
        let isURL: Bool

        @MainActor init(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = trimmed.lowercased()
            text = lower
            var bare = Substring(lower)
            for scheme in ["https://", "http://"] where bare.hasPrefix(scheme) { bare = bare.dropFirst(scheme.count); break }
            if bare.hasPrefix("www.") { bare = bare.dropFirst(4) }
            self.bare = String(bare)
            let keyword = SearchKeywords.match(trimmed)
            query = keyword.map { SearchFeatures.collapsed($0.query) } ?? SearchFeatures.collapsed(lower)
            length = lower.count
            prefix = String(lower.prefix(8))
            isURL = keyword == nil && URLFixup.url(from: trimmed) != nil
        }

        /// Text already trimmed and lowercased that is no keyword search, read without
        /// `URLFixup` (the pretraining's synthetic sessions, off the main thread).
        nonisolated init(plain text: String, isURL: Bool) {
            self.text = text
            var bare = Substring(text)
            for scheme in ["https://", "http://"] where bare.hasPrefix(scheme) { bare = bare.dropFirst(scheme.count); break }
            if bare.hasPrefix("www.") { bare = bare.dropFirst(4) }
            self.bare = String(bare)
            query = SearchFeatures.collapsed(text)
            length = text.count
            prefix = String(text.prefix(8))
            self.isURL = isURL
        }
    }

    // MARK: Candidates

    struct Candidate {
        /// Features 6–10, in this order.
        enum Kind: Int, CaseIterable {
            case typedURL, typedSearch, suggestion, history, openTab
            var isSearch: Bool { self == .typedSearch || self == .suggestion }
        }

        var kind: Kind
        let url: URL
        /// Identity: "u:" + normalised URL, or "s:" + the search query. The label compares these.
        let key: String
        /// Rank within its source list (typed row, suggestions, history, open tabs), from 0.
        var rank: Int
        var visits: Int
        var lastVisit: Date?
        /// Lowercased: the row as text (URL without scheme and "www.", or the query), the URL's
        /// host without "www." (also for a search: the engine's), host[:port] + path (URL
        /// kinds), the title (searches: the query) and the whole URL (URL kinds).
        let text: String
        let textLength: Int
        let host: String
        let hostPath: String
        var title: String
        let urlText: String
        /// Feature 24: the rule scorer would load this one (set by `candidates`).
        var rulePick = false
        /// Feature 26: how many of the session's earlier typed texts, back to back up to this
        /// one, had this candidate as the rule scorer's top-1 (`URLParts.streak`).
        var streak = 0
        /// Features 27, 28: `SearchPredictor.sitePrior` for its host (nil: none).
        var sitePrior: Float?

        /// May load hidden or get a connection: http(s) and not "Switch to Tab". The Preloader
        /// checks the rest (rule 4).
        var preloadable: Bool {
            guard kind != .openTab, let scheme = url.scheme?.lowercased() else { return false }
            return scheme == "https" || scheme == "http"
        }
    }

    /// The bar's rows as candidates. Commands, rows without a URL are left out. A `.url` row
    /// that is not the typed text is the command bar's inline completion of a history host:
    /// it counts as history. A history row without its own visit count (the omnibox's
    /// completed host root) gets its host's: the sum of the visits and the latest visit of the
    /// history rows on that host.
    ///
    /// Two rows for one page (the typed "github.com" and the visited "https://github.com/") are
    /// one candidate: a history hit with the URL of the first row, which is what Return opens.
    /// The Preloader adopts only that exact URL, and as two candidates they would split the
    /// net's margin between them.
    static func candidates(from rows: [Suggestion], typed: Typed, urls: URLParts? = nil) -> [Candidate] {
        let urls = urls ?? URLParts()
        var out: [Candidate] = []
        out.reserveCapacity(rows.count)
        var ranks = [0, 0, 0, 0]
        for row in rows {
            guard let url = row.url else { continue }
            let kind: Candidate.Kind
            let query = row.kind == .search ? collapsed(row.title.lowercased()) : ""
            switch row.kind {
            case .command: continue
            case .openTab: kind = .openTab
            case .history: kind = .history
            case .url: kind = row.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == typed.text ? .typedURL : .history
            case .search: kind = query == typed.query ? .typedSearch : .suggestion
            }
            let source: Int
            switch kind {
            case .typedURL, .typedSearch: source = 0
            case .suggestion: source = 1
            case .history: source = 2
            case .openTab: source = 3
            }
            let rank = ranks[source]
            ranks[source] += 1
            if kind.isSearch {
                out.append(Candidate(kind: kind, url: url, key: "s:" + query, rank: rank, visits: 0, lastVisit: nil,
                                     text: query, textLength: query.count, host: bareHost(url), hostPath: "", title: query, urlText: ""))
            } else {
                let parts = urls.parts(url)
                if kind != .openTab, let first = out.firstIndex(where: { $0.kind != .openTab && $0.key == parts.key }) {
                    out[first].visits = max(out[first].visits, row.visits)
                    out[first].lastVisit = [out[first].lastVisit, row.lastVisit].compactMap { $0 }.max()
                    if out[first].kind == .typedURL, kind == .history {
                        out[first].kind = .history
                        out[first].rank = rank
                        out[first].title = row.title.lowercased()
                    }
                    continue
                }
                out.append(Candidate(kind: kind, url: url, key: kind == .openTab ? "t:" + parts.key : parts.key, rank: rank, visits: row.visits, lastVisit: row.lastVisit,
                                     text: parts.text, textLength: parts.textLength, host: parts.host, hostPath: parts.hostPath,
                                     title: row.title.lowercased(), urlText: parts.urlText))
            }
        }
        let rowsAsGiven = out
        for i in out.indices where out[i].kind == .history && out[i].visits == 0 && out[i].lastVisit == nil {
            for other in rowsAsGiven where other.kind == .history && other.host == out[i].host {
                guard let visit = other.lastVisit else { continue }
                out[i].visits += other.visits
                out[i].lastVisit = max(out[i].lastVisit ?? .distantPast, visit)
            }
        }
        annotate(&out, typed: typed, urls: urls)
        return out
    }

    /// Features 24, 26–28 of a candidate list: the rules' pick, the session's streaks and the
    /// site priors. Remembers the list's URLs (`SearchPredictor.probability(for:)`).
    static func annotate(_ candidates: inout [Candidate], typed: Typed, urls: URLParts) {
        let choice = rules(candidates, typed: typed)
        if choice.load, let pick = choice.top { candidates[pick].rulePick = true }
        for i in candidates.indices {
            candidates[i].streak = urls.streak(of: candidates[i].key, typed: typed.text)
            if !candidates[i].kind.isSearch, !candidates[i].host.isEmpty { candidates[i].sitePrior = urls.prior(for: candidates[i].host) }
        }
        urls.latest = candidates.map(\.url)
    }

    /// Feature 26 for `key` from the session's rule top-1s (`tops`, oldest first, one per
    /// distinct typed text): how many of them, back to back up to the newest, were `key`.
    /// The entry of `typed` itself (an earlier stage of the same text) is skipped.
    nonisolated static func streak(of key: String, typed: String, tops: [(typed: String, key: String)]) -> Int {
        var count = 0
        for top in tops.reversed() where top.typed != typed {
            guard top.key == key else { break }
            count += 1
            if count >= maxStreak { break }
        }
        return count
    }

    nonisolated static let maxStreak = 4

    /// What a URL candidate's URL reads as (its identity and features 2, 3, 5, 23), computed
    /// once per URL: the same history rows come back at every keystroke and stage, and parsing
    /// them was half the per-keystroke cost (measured in a debug build: 46 of 140 µs for 10
    /// candidates). The predictor keeps one per typing session (at most `limit` URLs).
    @MainActor final class URLParts {
        struct Parts {
            let key: String
            /// Lowercased: the URL without scheme and "www.", host without "www.", host[:port] +
            /// path, the whole URL.
            let text: String
            let textLength: Int
            let host: String
            let hostPath: String
            let urlText: String
        }

        static let limit = 256
        private var cache: [String: Parts] = [:]
        /// The session's rule top-1 key per distinct typed text, oldest first (feature 26).
        private(set) var tops: [(typed: String, key: String)] = []
        /// `SearchPredictor.sitePrior` per host, asked once per session.
        private var priors: [String: Float?] = [:]
        /// The URLs of the latest candidate list, in candidate order.
        var latest: [URL] = []

        func parts(_ url: URL) -> Parts {
            if let known = cache[url.absoluteString] { return known }
            let text = URLDisplay.parts(url).text.lowercased()
            let parts = Parts(key: SearchFeatures.urlKey(url), text: text, textLength: text.count, host: SearchFeatures.bareHost(url),
                              hostPath: String(text.prefix { $0 != "?" && $0 != "#" }), urlText: url.absoluteString.lowercased())
            if cache.count >= Self.limit { cache.removeAll(keepingCapacity: true) }
            cache[url.absoluteString] = parts
            return parts
        }

        /// The rule top-1 of `typed`'s latest candidate list (nil: the list was empty). A text
        /// typed again moves to the end, like the predictor's snapshots.
        func noteTop(_ key: String?, typed: String) {
            tops.removeAll { $0.typed == typed }
            if let key { tops.append((typed, key)) }
            if tops.count > 32 { tops.removeFirst(tops.count - 32) }
        }

        func streak(of key: String, typed: String) -> Int { SearchFeatures.streak(of: key, typed: typed, tops: tops) }

        func prior(for host: String) -> Float? {
            if let known = priors[host] { return known }
            let value = SearchPredictor.sitePrior?(host).map { $0.isFinite ? min(max($0, 0), 1) : 0 }
            if priors.count >= Self.limit { priors.removeAll(keepingCapacity: true) }
            priors[host] = value
            return value
        }

        func removeAll() {
            cache.removeAll()
            tops.removeAll()
            priors.removeAll()
            latest.removeAll()
        }
    }

    /// The identity key of what a row opens (nil: a command, nothing to learn).
    static func key(for row: Suggestion) -> String? {
        guard row.kind != .command, let url = row.url else { return nil }
        if row.kind == .search { return "s:" + collapsed(row.title.lowercased()) }
        // "Switch to Tab" is its own pick: it never labels the row that would load that page.
        return row.kind == .openTab ? "t:" + urlKey(url) : urlKey(url)
    }

    /// "u:" + the URL with scheme and host lowercased, no "www.", credentials, fragment or
    /// trailing "/": the same page however the row wrote it.
    nonisolated static func urlKey(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "u:" + url.absoluteString }
        components.user = nil
        components.password = nil
        components.fragment = nil
        components.scheme = components.scheme?.lowercased()
        if var host = components.percentEncodedHost?.lowercased() {
            if host.hasPrefix("www.") { host.removeFirst(4) }
            components.percentEncodedHost = host
        }
        while components.percentEncodedPath.hasSuffix("/") { components.percentEncodedPath.removeLast() }
        return "u:" + (components.string ?? url.absoluteString)
    }

    nonisolated static func bareHost(_ url: URL) -> String {
        let host = url.host?.lowercased() ?? ""
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    nonisolated static func collapsed(_ text: String) -> String {
        // Plain words with single spaces between them (nearly every row) stay as they are.
        var previous = UInt8(ascii: " ")
        let isCollapsed = text.utf8.allSatisfy { byte in
            defer { previous = byte }
            return byte > 0x20 && byte < 0x7F || byte == 0x20 && previous != 0x20
        }
        if isCollapsed, previous != 0x20 || text.isEmpty { return text }
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: Features

    /// Writes candidate `c`'s 29 features to `out`. `stats` nil (not loaded yet): the
    /// statistics' features read as for a candidate never picked. `prefixTotal`: the decayed
    /// picks after this prefix (looked up once per keystroke, not per candidate).
    nonisolated static func fill(_ out: UnsafeMutablePointer<Float>, _ c: Candidate, typed: Typed, time: SearchTime, now: Date,
                     tabHost: String?, stats: SearchPredictorStats?, prefixTotal: Float) {
        @inline(__always) func flag(_ value: Bool) -> Float { value ? 1 : 0 }
        let search = c.kind.isSearch
        out[0] = min(Float(typed.length) / 20, 1)
        out[1] = c.textLength > 0 ? min(Float(typed.length) / Float(c.textLength), 1) : 0
        out[2] = flag(!search && !typed.bare.isEmpty && c.host.hasPrefix(typed.bare))
        out[3] = flag(!search && !typed.bare.isEmpty && c.hostPath.hasPrefix(typed.bare))
        out[4] = flag(startsWord(typed.query, in: c.title))
        out[5] = flag(!typed.query.isEmpty && (contains(typed.query, in: c.title) || contains(typed.query, in: c.text) || contains(typed.query, in: c.urlText)))
        for kind in Candidate.Kind.allCases { out[6 + kind.rawValue] = flag(c.kind == kind) }
        out[11] = min(Float(c.rank) / 5, 1)
        out[12] = min(Float(log1p(Double(c.visits)) / log1p(1000)), 1)
        let prior: Float = time.weekend ? 2.0 / 7 : 5.0 / 7
        if let stats {
            let record = stats.record(stats.key(.candidate, c.key))
            let values = record.map { $0.values * SearchPredictorStats.decay(from: $0.day, to: time.day) } ?? SIMD16<Float>(repeating: 0)
            let picks = values[0]
            out[25] = record.map { pickRecency(days: time.day - $0.day) } ?? 0
            let pair = stats.values(stats.key(.pair, typed.prefix, c.key), day: time.day)[0]
            out[13] = min(log1p(picks) / log1p(200), 1)
            out[15] = prefixTotal > 0 ? min(pair / prefixTotal, 1) : 0
            out[16] = min(log1p(pair) / log1p(50), 1)
            out[17] = min((values[1 + time.block] + 1.0 / Float(SearchPredictorStats.blocks)) / (picks + 1), 1)
            out[18] = min((values[time.weekend ? 10 : 9] + prior) / (picks + 1), 1)
        } else {
            out[25] = 0
            out[13] = 0
            out[15] = 0
            out[16] = 0
            out[17] = 1.0 / Float(SearchPredictorStats.blocks)
            out[18] = prior
        }
        out[14] = c.lastVisit.map { Float(exp(-max(0, now.timeIntervalSince($0)) / 3_600 / 72)) } ?? 0
        let angle = 2 * Double.pi * time.hour / 24
        out[19] = Float(sin(angle))
        out[20] = Float(cos(angle))
        out[21] = flag(time.weekend)
        out[22] = flag(tabHost.map { !$0.isEmpty && $0 == c.host } ?? false)
        out[23] = flag(search ? c.text.hasPrefix(typed.query) : (!typed.bare.isEmpty && c.text.hasPrefix(typed.bare)))
        out[24] = flag(c.rulePick)
        out[26] = Float(min(c.streak, maxStreak)) / Float(maxStreak)
        out[27] = c.sitePrior ?? 0
        out[28] = flag(c.sitePrior != nil)
    }

    /// Feature 25: 1 − log1p(minutes since the last pick) / log1p(minutes in 90 days), so a pick
    /// a minute ago reads 0.94, an hour ago 0.65, a day 0.38, a month 0.09; never picked 0. (The
    /// statistics stamp days in Float32: about 1.5 minutes of resolution.)
    nonisolated static func pickRecency(days: Float) -> Float {
        let minutes = max(0, days) * 1_440
        return 1 - min(log1p(minutes) / log1p(90 * 1_440), 1)
    }

    /// `needle` starts a word of `text` (at its start or after a character that is not a
    /// letter or digit).
    nonisolated static func startsWord(_ needle: String, in text: String) -> Bool {
        guard !needle.isEmpty else { return false }
        if let answer = findPlain(needle, in: text, atWordStart: true) { return answer }
        var searchStart = text.startIndex
        while let found = text.range(of: needle, range: searchStart..<text.endIndex) {
            if found.lowerBound == text.startIndex { return true }
            let before = text[text.index(before: found.lowerBound)]
            if !(before.isLetter || before.isNumber) { return true }
            searchStart = text.index(after: found.lowerBound)
        }
        return false
    }

    nonisolated private static func contains(_ needle: String, in text: String) -> Bool {
        findPlain(needle, in: text, atWordStart: false) ?? text.contains(needle)
    }

    /// Both searches above by bytes, for a needle of plain ASCII (every candidate is searched for
    /// the typed text at every keystroke). Nil where characters and bytes may disagree: another
    /// needle, one of the two signs that other characters are equivalent to (; and `), or a
    /// match beside a character that isn't ASCII (it could be an accent on the needle's letter).
    nonisolated private static func findPlain(_ needle: String, in text: String, atWordStart: Bool) -> Bool? {
        needle.utf8.withContiguousStorageIfAvailable { needle -> Bool? in
            guard !needle.isEmpty, needle.allSatisfy({ $0 >= 0x20 && $0 < 0x7F && $0 != 0x3B && $0 != 0x60 }) else { return nil }
            return text.utf8.withContiguousStorageIfAvailable { text -> Bool? in
                guard let base = text.baseAddress, let wanted = needle.baseAddress else { return nil }
                var start = 0
                while let found = memmem(base + start, text.count - start, wanted, needle.count) {
                    let at = UnsafeRawPointer(found) - UnsafeRawPointer(base), end = at + needle.count
                    guard end == text.count || text[end] < 0x80, at == 0 || text[at - 1] < 0x80 else { return nil }
                    if !atWordStart || at == 0 || isalnum(Int32(text[at - 1])) == 0 { return true }
                    guard at == 1 || text[at - 2] < 0x80 else { return nil }   // part of the letter before the match?
                    start = at + 1
                }
                return false
            } ?? nil
        } ?? nil
    }

    // MARK: Rule scorer

    struct RuleChoice {
        /// Candidate indices, best first: the rule's pick, then the bar's order.
        let order: [Int]
        /// The pick may load hidden.
        let load: Bool
        /// The pick is the search results page for the typed text.
        let isSearch: Bool
        /// The rules' top-1 (what the gate compares the net with): the pick, else the bar's first row.
        var top: Int? { order.first }
    }

    /// Performance until the net has earned its place, docs "Rule scorer": a
    /// history hit whose host or URL the typed text prefixes, typed ≥ 2 characters, visits
    /// ≥ 3 → load it. Otherwise text that is not a URL, ≥ 3 characters → the search results
    /// page for exactly the typed text. A typed-but-unvisited URL never loads early.
    nonisolated static func rules(_ candidates: [Candidate], typed: Typed) -> RuleChoice {
        var pick: Int?
        var isSearch = false
        if typed.length >= 2, !typed.bare.isEmpty {
            pick = candidates.firstIndex {
                $0.kind == .history && $0.visits >= 3 && $0.preloadable
                    && ($0.host.hasPrefix(typed.bare) || $0.hostPath.hasPrefix(typed.bare))
            }
        }
        if pick == nil, !typed.isURL, typed.length >= 3 {
            pick = candidates.firstIndex { $0.kind == .typedSearch }
            isSearch = pick != nil
        }
        var order: [Int] = []
        order.reserveCapacity(candidates.count)
        if let pick { order.append(pick) }
        for i in candidates.indices where i != pick { order.append(i) }
        return RuleChoice(order: order, load: pick != nil, isSearch: isSearch)
    }
}
