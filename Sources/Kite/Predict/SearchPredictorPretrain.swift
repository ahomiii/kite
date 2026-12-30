import Foundation

/// Net A's cold start (docs/predict-nets/net-a-search.md, "Pretraining"): synthetic typing
/// sessions built from the user's own history (its most visited hosts and their visit counts),
/// turned into sample rows exactly as the predictor turns real sessions into them (the same
/// candidate kinds, rules, statistics, streaks and features), plus searches typed out and
/// completed from suggestions, typed URLs of new sites and abandoned bars.
///
/// The predictor's first training (no net yet) trains on these alone: a net that ranks like
/// a sensible prior from the first keystroke. Later trainings mix them in, older than every
/// real row and at `weight(realCommits:)` (0.3 falling to 0 at 300 real commits), so the real
/// samples take over. Runs on the predictor's I/O queue (utility QoS); the hosts stay in
/// memory, nothing of them is written (the rows are numbers, and only the trained net is kept).
/// Measured by `-KiteSearchNetSelfTest` (see the doc).
enum SearchPretrain {
    /// A visited host and its visits (`HistoryStore.topSites`).
    struct Site: Sendable {
        let host: String
        let visits: Int
        let lastVisit: Date
    }

    static let sessions = 240
    static let baseWeight: Float = 0.3
    /// Real commits after which no synthetic rows are mixed in.
    static let realCommitsToTakeOver = 300
    /// Hosts used (the most visited); fewer than `minSites` are topped up with made-up ones.
    static let maxSites = 40
    static let minSites = 12

    static func weight(realCommits: Int) -> Float {
        baseWeight * max(0, 1 - Float(realCommits) / Float(realCommitsToTakeOver))
    }

    private static let words = [
        "weather", "news", "recipe", "train", "music", "maps", "cinema", "football", "stock", "gift",
        "yoga", "swift", "python", "translate", "flights", "hotel", "pizza", "movie", "time", "currency",
        "bus", "podcast", "jobs", "apartment", "dentist", "pharmacy", "concert", "marathon", "cookies", "garden",
    ]

    /// Sample rows of `sessions` synthetic sessions (`SearchNet.width` each, oldest first):
    /// groups and commits numbered negative (never a real id), every row's weight × `weight`.
    static func samples(sites raw: [Site], now: Date, weight: Float, sessions: Int = sessions,
                        seed: UInt64 = 0x5052_4554_5241_494E) -> Trainer.Samples {
        var random = TinyNet.Random(seed: seed)
        func uniform() -> Float { random.nextFloat() }
        func pick<T>(_ items: [T]) -> T { items[min(items.count - 1, Int(uniform() * Float(items.count)))] }

        // Hosts without "www.", merged, the most visited first.
        var merged: [String: (visits: Int, last: Date)] = [:]
        for site in raw {
            var host = site.host.lowercased()
            if host.hasPrefix("www.") { host.removeFirst(4) }
            guard !host.isEmpty, site.visits > 0 else { continue }
            let known = merged[host]
            merged[host] = ((known?.visits ?? 0) + site.visits, max(known?.last ?? .distantPast, site.lastVisit))
        }
        var sites = merged.map { Site(host: $0.key, visits: $0.value.visits, lastVisit: $0.value.last) }
            .sorted { $0.visits > $1.visits || ($0.visits == $1.visits && $0.host < $1.host) }
        if sites.count > maxSites { sites.removeLast(sites.count - maxSites) }
        if sites.count < minSites {
            let syllables = ["ka", "lo", "mi", "ne", "ro", "ta", "vi", "zu", "be", "do", "ga", "pe"]
            var k = 0
            while sites.count < minSites {
                let host = syllables[k % syllables.count] + syllables[(k * 5 + 3) % syllables.count] + syllables[(k * 7 + 1) % syllables.count] + ".example"
                if !sites.contains(where: { $0.host == host }) {
                    sites.append(Site(host: host, visits: max(2, 40 / (k + 1)), lastVisit: now.addingTimeInterval(-Double(k) * 7_200)))
                }
                k += 1
            }
        }
        let totalVisits = sites.reduce(0) { $0 + $1.visits }

        func history(_ site: Site, rank: Int, at t: Date) -> SearchFeatures.Candidate {
            let url = URL(string: "https://\(site.host)/") ?? URL(string: "https://invalid.example/")!
            return SearchFeatures.Candidate(kind: .history, url: url, key: SearchFeatures.urlKey(url), rank: rank, visits: site.visits,
                                            lastVisit: t.addingTimeInterval(-max(0, now.timeIntervalSince(site.lastVisit))),
                                            text: site.host, textLength: site.host.count, host: site.host, hostPath: site.host,
                                            title: site.host, urlText: url.absoluteString)
        }
        func search(_ query: String, typed: Bool, rank: Int) -> SearchFeatures.Candidate {
            let url = URL(string: "https://search.invalid/?q=" + (query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "q"))!
            return SearchFeatures.Candidate(kind: typed ? .typedSearch : .suggestion, url: url, key: "s:" + query, rank: rank, visits: 0,
                                            lastVisit: nil, text: query, textLength: query.count, host: "search.invalid", hostPath: "",
                                            title: query, urlText: "")
        }
        func typedURL(_ text: String) -> SearchFeatures.Candidate {
            let url = URL(string: "https://" + text) ?? URL(string: "https://invalid.example/")!
            return SearchFeatures.Candidate(kind: .typedURL, url: url, key: SearchFeatures.urlKey(url), rank: 0, visits: 0, lastVisit: nil,
                                            text: text, textLength: text.count, host: SearchFeatures.bareHost(url), hostPath: text,
                                            title: text, urlText: url.absoluteString)
        }
        /// The bar's candidates for `text`: the typed row, suggestions (not for a URL), history
        /// hits on hosts the text prefixes (most visited first, up to 4).
        func candidates(_ text: String, suggestions: [String], at t: Date) -> [SearchFeatures.Candidate] {
            let isURL = text.contains(".") && !text.contains(" ")
            var out = [isURL ? typedURL(text) : search(text, typed: true, rank: 0)]
            if !isURL { for (i, s) in suggestions.prefix(3).enumerated() where s != text { out.append(search(s, typed: false, rank: i)) } }
            for (i, site) in sites.filter({ $0.host.hasPrefix(text) }).prefix(4).enumerated() {
                let hit = history(site, rank: i, at: t)
                // A typed URL that is in history is one candidate, the history hit (as `candidates(from:)`).
                if out[0].kind == .typedURL, out[0].key == hit.key { out[0] = hit } else { out.append(hit) }
            }
            return out
        }
        func suggestions(for text: String, target: String?) -> [String] {
            guard !text.contains(".") else { return [] }
            var out: [String] = []
            if let target, target.hasPrefix(text), target != text, text.count >= 2 { out.append(target) }
            for word in words where word.hasPrefix(text) && !out.contains(word) && out.count < 3 { out.append(word) }
            while out.count < 2 { out.append(text + " " + pick(words)) }
            return out
        }

        var stats = SearchPredictorStats(salt: random.next())
        var values: [Float] = []
        values.reserveCapacity(sessions * 6 * 7 * SearchNet.width)
        var rows = 0
        var nextID: Float = -1
        var t = now.addingTimeInterval(-30 * 86_400)
        let width = SearchFeatures.count

        for _ in 0..<sessions {
            t = t.addingTimeInterval(Double(1_800 + uniform() * 14_400))
            var texts: [String] = []
            var lists: [[String]] = []   // suggestions per text
            var opened: String?
            let draw = uniform()
            if draw < 0.55 {
                // A visited site, typed until it is the first history hit (sometimes a little more).
                var choice = Int(uniform() * Float(totalVisits))
                let site = sites.first { choice -= $0.visits; return choice < 0 } ?? sites[0]
                let host = Array(site.host)
                var n = 1
                while n < host.count {
                    let prefix = String(host[0..<n])
                    if n >= 2, sites.first(where: { $0.host.hasPrefix(prefix) })?.host == site.host { break }
                    n += 1
                }
                if uniform() < 0.3 { n = min(host.count, n + 1 + Int(uniform() * 2)) }
                if uniform() < 0.1 { n = host.count }
                texts = (1...n).map { String(host[0..<$0]) }
                lists = texts.map { suggestions(for: $0, target: nil) }
                // The history row's key as `history(_:rank:at:)` makes it: a host from history that
                // is no valid URL host (on macOS 13 `URL(string:)` refuses one with a space or
                // non-ASCII letters) must not trap the training queue.
                opened = SearchFeatures.urlKey(URL(string: "https://\(site.host)/") ?? URL(string: "https://invalid.example/")!)
            } else if draw < 0.82 {
                // A search, typed out (Return) or completed from a suggestion (a click).
                let query = uniform() < 0.7 ? pick(words) : pick(words) + " " + pick(words)
                let chars = Array(query)
                let clicks = uniform() < 0.5 && chars.count > 3
                let end = clicks ? min(chars.count - 1, 3 + Int(uniform() * 3)) : chars.count
                texts = (1...max(1, end)).map { String(chars[0..<$0]) }
                lists = texts.map { suggestions(for: $0, target: query) }
                opened = "s:" + query
            } else if draw < 0.9 {
                // A new site's URL typed in full.
                let host = pick(words) + String(Int(uniform() * 90) + 10) + ".com"
                texts = (1...host.count).map { String(Array(host)[0..<$0]) }
                lists = texts.map { suggestions(for: $0, target: nil) }
                opened = SearchFeatures.urlKey(URL(string: "https://" + host)!)
            } else {
                // Abandoned after 2–4 characters.
                let source = uniform() < 0.5 ? pick(words) : pick(sites).host
                let chars = Array(source)
                texts = (1...min(chars.count, 2 + Int(uniform() * 3))).map { String(chars[0..<$0]) }
                lists = texts.map { suggestions(for: $0, target: nil) }
            }

            let time = SearchTime(t)
            var tops: [(typed: String, key: String)] = []
            var prefixes: [String] = []
            let weights = SearchNet.weights(typedLengths: texts.map(\.count), factor: opened == nil ? SearchNet.abandonedWeight : 1)
            for (k, text) in texts.enumerated() {
                let typed = SearchFeatures.Typed(plain: text, isURL: text.contains(".") && !text.contains(" "))
                var list = candidates(text, suggestions: lists[k], at: t)
                let choice = SearchFeatures.rules(list, typed: typed)
                if choice.load, let top = choice.top { list[top].rulePick = true }
                for i in list.indices { list[i].streak = SearchFeatures.streak(of: list[i].key, typed: text, tops: tops) }
                if let top = choice.top { tops.removeAll { $0.typed == text }; tops.append((text, list[top].key)) }
                if !typed.prefix.isEmpty, !prefixes.contains(typed.prefix) { prefixes.append(typed.prefix) }
                let prefixTotal = stats.values(stats.key(.prefix, typed.prefix), day: time.day)[0]
                let group = nextID
                nextID -= 1
                let start = values.count
                values.append(contentsOf: repeatElement(0, count: list.count * SearchNet.width))
                values.withUnsafeMutableBufferPointer { buffer in
                    for (i, candidate) in list.enumerated() {
                        let row = buffer.baseAddress! + start + i * SearchNet.width
                        SearchFeatures.fill(row, candidate, typed: typed, time: time, now: t, tabHost: nil, stats: stats, prefixTotal: prefixTotal)
                        row[width + SearchNet.Target.label] = candidate.key == opened ? 1 : 0
                        row[width + SearchNet.Target.group] = group
                        row[width + SearchNet.Target.ruleTop] = choice.top == i ? 1 : 0
                        row[width + SearchNet.Target.weight] = weights[k] * weight
                    }
                }
                rows += list.count
            }
            // The commit id: the first snapshot's (negative, like every synthetic id).
            let commitID = nextID + Float(texts.count)
            var row = rows - 1
            for _ in 0..<texts.count {
                let group = values[row * SearchNet.width + SearchNet.Column.group]
                while row >= 0, values[row * SearchNet.width + SearchNet.Column.group] == group {
                    values[row * SearchNet.width + SearchNet.Column.commit] = commitID
                    row -= 1
                }
            }
            if let opened { stats.recordPick(opened, prefixes: prefixes, time: time) }
            t = t.addingTimeInterval(Double(texts.count) * 0.2)
        }
        return Trainer.Samples(values: values, rows: rows, inputWidth: SearchFeatures.count, targetWidth: SearchNet.targetWidth)
    }
}
