import UIKit

/// Address-field suggestions, Safari's order: a Top Hit (inline-completable when what was
/// typed starts its address), the search row and the search engine's suggestions, then
/// open tabs, bookmarks, history and reading list matches.
///
/// Results arrive in stages through the same completion: local ones at once (bookmarks,
/// reading list, open tabs; history a few ms later from SQLite), the engine's
/// suggestions after a 150 ms pause in typing. A newer keystroke cancels the older
/// network request and drops older results.
///
/// Within each kind, rows the user opened before after the same typed prefix come first, most
/// picked first (`SuggestionPicks`, Performance only, never private windows); a page picked
/// often enough is the Top Hit itself, completed to its full address.
@MainActor
final class SuggestionEngine {
    static let shared = SuggestionEngine()

    /// A local thing that may match.
    struct Candidate: Hashable {
        enum Source: Int, Hashable { case openTab, bookmark, history, readingList }
        var source: Source
        var title: String
        var url: URL
        var visits = 0
        var lastVisit: Date?
        var tabID: UUID?
        /// Decayed picks of this page after the typed prefix (`SuggestionPicks`; 0: none).
        var picks: Float = 0
    }

    // Dependencies (replaced in tests).
    var session = URLSession(configuration: {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return configuration
    }())
    var debounce: TimeInterval = 0.15
    var historySearch: (String, Int, @escaping @Sendable ([HistoryStore.Entry]) -> Void) -> Void = { text, limit, done in
        HistoryStore.shared.search(text, limit: limit, completion: done)
    }
    var savedItems: (String) -> [Candidate] = { text in
        BookmarkStore.shared.search(text, limit: 20).compactMap { node in
            node.url.map { Candidate(source: .bookmark, title: node.title, url: $0) }
        } + ReadingList.shared.items.filter {
            $0.title.lowercased().contains(text.lowercased()) || URLText.display($0.url).lowercased().contains(text.lowercased())
        }.prefix(10).map { Candidate(source: .readingList, title: $0.title, url: $0.url, lastVisit: $0.added) }
    }
    var remoteEnabled: () -> Bool = { Preferences.shared.searchSuggestions }
    var engine: () -> SearchEngine = { Preferences.shared.searchEngine }
    /// The typing predictor's prefix → pick statistics for the window (nil: none, private,
    /// Efficiency, not loaded yet). A copy-on-write value: read off the main thread too.
    var pickStats: (TabStore) -> SearchPredictorStats? = { SearchPredictor.pickStats(in: $0) }

    private var generation = 0
    private var task: URLSessionDataTask?
    private var pendingRemote: DispatchWorkItem?
    /// Recent answers of the engine (backspacing shows them again without a request).
    private var remoteCache: [String: [String]] = [:]
    private var remoteCacheOrder: [String] = []

    // MARK: Query

    func query(_ text: String, store: TabStore?, ranked: (([Suggestion]) -> Void)? = nil,
               completion: @escaping ([Suggestion]) -> Void) {
        generation += 1
        let current = generation
        task?.cancel()
        task = nil
        pendingRemote?.cancel()
        pendingRemote = nil
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { completion([]); return }

        var tabs: [Candidate] = []
        if let store {
            let selected = store.selected
            tabs = store.visibleTabs.compactMap { tab in
                guard tab !== selected, let url = tab.url, !tab.isBlank else { return nil }
                return Candidate(source: .openTab, title: tab.title, url: url, lastVisit: tab.lastActive, tabID: tab.id)
            }
        }
        var saved = savedItems(trimmed)
        // One hash per keystroke when nothing was picked after this prefix; else one per row
        // here (open tabs, saved items) and history's on the history queue.
        let picks = store.flatMap { pickStats($0) }.flatMap { SuggestionPicks(typed: trimmed, stats: $0) }
        if let picks {
            picks.apply(&tabs)
            picks.apply(&saved)
        }
        var history: [Candidate] = []
        let engine = engine()
        let cacheKey = engine.rawValue + "\n" + trimmed.lowercased()
        var remote: [String] = remoteCache[cacheKey] ?? []
        // The synchronous list is for display. Replacing a preload with it
        // would cancel the same history hit on every keystroke.
        var historyReady = false
        let publish = {
            let results = Self.assemble(trimmed, candidates: tabs + saved + history, remote: remote)
            completion(results)
            if historyReady, current == self.generation { ranked?(results) }
        }
        publish()

        historySearch(trimmed, 12) { entries in
            // On the history queue: the rows and their picks.
            var found = entries.map {
                Candidate(source: .history, title: $0.title, url: $0.url, visits: $0.visits, lastVisit: $0.lastVisit)
            }
            picks?.apply(&found)
            DispatchQueue.main.async { [found] in
                MainActor.assumeIsolated {
                    guard current == self.generation else { return }
                    history = found
                    historyReady = true
                    publish()
                }
            }
        }

        guard remoteEnabled(), remoteCache[cacheKey] == nil, Self.wantsRemote(trimmed),
              let url = engine.suggestURL(for: trimmed) else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, current == self.generation else { return }
                let task = self.session.dataTask(with: url) { data, _, _ in
                    let phrases = data.map(Self.parseRemote) ?? []
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self.cacheRemote(cacheKey, phrases)
                            guard current == self.generation else { return }
                            remote = phrases
                            publish()
                        }
                    }
                }
                self.task = task
                task.resume()
            }
        }
        pendingRemote = work
        DispatchQueue.main.asyncAfter(deadline: .now() + debounce, execute: work)
    }

    // MARK: Warm-up

    /// The address field took focus (`installWarmUp`): the typing predictor's statistics load
    /// now rather than at the first keystroke (so the first rows are ranked by them), and where
    /// preloading is allowed (Performance, `Predict.allowed`, not a private window) the search
    /// connections open before the first keystroke (the Mac's `SuggestionEngine.barOpened`;
    /// docs/research/engine-survey/preload.md, F2):
    /// - the search engine's origin is preconnected in the page's session (`Preconnect`, once
    ///   per origin per 30 s);
    /// - with search suggestions on, a HEAD with an empty query goes to the suggestion endpoint
    ///   on this engine's own `session` (the pool its suggestion requests use), at most once per
    ///   `warmInterval`, 1 s timeout, cache ignored.
    /// Nothing typed is sent: both requests are made before anything is typed, with fixed URLs.
    func barOpened(in store: TabStore) {
        guard !store.isPrivate else { return }
        SearchPredictor.barOpened(in: store)
        guard Predict.allowed, SearchPredictor.mayPredict(in: store) else { return }
        let engine = engine()
        let transport = warmTransport ?? WarmTransport(preconnect: { url, store in Preconnect.hint(url, in: store) },
                                                       head: { [session] request in session.dataTask(with: request).resume() })
        transport.preconnect(engine.searchURL(for: ""), store)
        guard remoteEnabled(), let url = engine.suggestURL(for: "") else { return }
        let now = Date()
        guard now.timeIntervalSince(lastSuggestWarm) >= Self.warmInterval else { return }
        lastSuggestWarm = now
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1)
        request.httpMethod = "HEAD"
        transport.head(request)
    }

    static let warmInterval: TimeInterval = 30
    private var lastSuggestWarm = Date.distantPast

    /// How the warm-up reaches the network (nil: Preconnect and `session`; tests replace it).
    struct WarmTransport {
        var preconnect: @MainActor (URL, TabStore) -> Void
        var head: @MainActor (URLRequest) -> Void
    }
    var warmTransport: WarmTransport?

    func resetWarmUpForTesting() { lastSuggestWarm = .distantPast }

    /// Calls `barOpened` whenever an address field (either chrome's, `addressField`) takes focus,
    /// for the window it is in. Watched through the text field's notification, so the chromes
    /// need no hook.
    static func installWarmUp() {
        NotificationCenter.default.addObserver(forName: UITextField.textDidBeginEditingNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let field = note.object as? UITextField, field.accessibilityIdentifier == "addressField",
                      let window = field.window,
                      let browser = BrowserViewController.all.first(where: { $0.viewIfLoaded?.window === window }) else { return }
                shared.barOpened(in: browser.store)
            }
        }
    }

    private func cacheRemote(_ key: String, _ phrases: [String]) {
        guard !phrases.isEmpty else { return }
        if remoteCache[key] == nil { remoteCacheOrder.append(key) }
        remoteCache[key] = phrases
        if remoteCacheOrder.count > 60 { remoteCache[remoteCacheOrder.removeFirst()] = nil }
    }

    /// No search suggestions for what is plainly an address.
    static func wantsRemote(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.hasPrefix("http:") || lower.hasPrefix("https:") || lower.hasPrefix("about:") { return false }
        if text.contains("/") && AddressInput.directURL(text) != nil { return false }
        return true
    }

    // MARK: Ranking (pure)

    /// OpenSearch JSON (`["q", ["a", "b"]]`) and DuckDuckGo/Brave variants (`[{"phrase": "a"}]`).
    nonisolated static func parseRemote(_ data: Data) -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        if let array = json as? [Any], array.count > 1, let list = array[1] as? [Any] {
            return list.compactMap { ($0 as? String) ?? (($0 as? [String: Any])?["phrase"] as? String) }
        }
        if let list = json as? [[String: Any]] { return list.compactMap { $0["phrase"] as? String } }
        return []
    }

    /// What was typed, as an address prefix ("https://www.Apple.com" → "apple.com").
    nonisolated static func addressPrefix(_ text: String) -> String {
        var lower = text.lowercased()
        for prefix in ["https://", "http://"] where lower.hasPrefix(prefix) { lower.removeFirst(prefix.count) }
        if lower.hasPrefix("www.") { lower.removeFirst(4) }
        return lower
    }

    enum Match: Int, Comparable {
        case none = 0, contains = 15, titleWord = 40, address = 100
        static func < (a: Match, b: Match) -> Bool { a.rawValue < b.rawValue }
    }

    static func match(_ text: String, _ candidate: Candidate) -> Match {
        let address = addressPrefix(text)
        let display = URLText.display(candidate.url).lowercased()
        if !address.isEmpty, display.hasPrefix(address) { return .address }
        let lower = text.lowercased()
        let title = candidate.title.lowercased()
        if title.hasPrefix(lower) { return .titleWord }
        let words = title.split { !$0.isLetter && !$0.isNumber }
        if words.contains(where: { $0.hasPrefix(lower) }) { return .titleWord }
        if display.contains(lower) || title.contains(lower) { return .contains }
        return .none
    }

    /// Visit count weighted by recency; saved things count as visited.
    static func frecency(_ candidate: Candidate, now: Date = Date()) -> Double {
        let age = candidate.lastVisit.map { max(0, now.timeIntervalSince($0)) / 86400 } ?? 30
        var visits = Double(max(candidate.visits, 1))
        switch candidate.source {
        case .bookmark: visits += 3
        case .openTab: visits += 1
        default: break
        }
        return visits / (1 + age / 7)
    }

    static func score(_ text: String, _ candidate: Candidate, now: Date = Date()) -> Double {
        let match = match(text, candidate)
        guard match != .none else { return 0 }
        return Double(match.rawValue) * (1 + log(1 + frecency(candidate, now: now)))
    }

    /// The Top Hit: the best address match (its address starts with what was typed, so
    /// the field can complete it inline). Typing a site's name gives the site itself
    /// ("app" → apple.com), not its deepest page, unless that page was picked after this
    /// prefix at least `SuggestionPicks.inlinePicks` times (then the page, completed to its
    /// full address). Without an address match, a page visited often whose title starts with
    /// the text. Pages picked after the prefix outrank the rest ("Switch to Tab" picks
    /// don't count here: they rank the tab row).
    static func topHit(_ text: String, candidates: [Candidate], now: Date = Date()) -> Suggestion? {
        let address = addressPrefix(text)
        let scored: [(candidate: Candidate, score: Double)] = candidates.map { ($0, score(text, $0, now: now)) }
        func picks(_ candidate: Candidate) -> Float { candidate.source == .openTab ? 0 : candidate.picks }
        let ranked = scored.filter { $0.score > 0 }.sorted { a, b in
            let (pa, pb) = (picks(a.candidate), picks(b.candidate))
            return pa != pb ? pa > pb : a.score > b.score
        }.map(\.candidate)
        if let best = ranked.first(where: { match(text, $0) == .address }) {
            let pickedPage = picks(best) >= SuggestionPicks.inlinePicks
            if !address.contains("/"), !pickedPage, let host = best.url.host, let scheme = best.url.scheme {
                let siteHost = URLText.host(best.url)
                let root = candidates.first { URLText.display($0.url).lowercased() == siteHost && $0.url.host == host }
                let url = root?.url ?? URL(string: "\(scheme)://\(host)/")!
                var title = siteHost
                if let root, !root.title.isEmpty { title = root.title }
                else if best.url.path.count <= 1, !best.title.isEmpty { title = best.title }
                return Suggestion(kind: .topHit, title: title, url: url, visits: root?.visits ?? 0, lastVisit: root?.lastVisit)
            }
            return Suggestion(kind: .topHit, title: best.title.isEmpty ? URLText.display(best.url) : best.title, url: best.url,
                              visits: best.visits, lastVisit: best.lastVisit, picks: picks(best))
        }
        if let best = ranked.first, match(text, best) == .titleWord,
           frecency(best, now: now) >= 2 || picks(best) >= SuggestionPicks.inlinePicks {
            return Suggestion(kind: .topHit, title: best.title, url: best.url, visits: best.visits, lastVisit: best.lastVisit,
                              picks: picks(best))
        }
        return nil
    }

    /// Everything in display order (deduplicated by URL: tab > bookmark > history > reading list).
    static func assemble(_ text: String, candidates: [Candidate], remote: [String], now: Date = Date()) -> [Suggestion] {
        var result: [Suggestion] = []
        var seen = Set<String>()
        let top = topHit(text, candidates: candidates, now: now)
        if let top, let url = top.url {
            result.append(top)
            seen.insert(BookmarkStore.key(url))
        }
        result.append(Suggestion(kind: .search, title: text, query: text))
        let lower = text.lowercased()
        var searches = Set([lower])
        for phrase in remote.prefix(6) where searches.insert(phrase.lowercased()).inserted && searches.count <= 5 {
            result.append(Suggestion(kind: .search, title: phrase, query: phrase))
        }
        let caps: [Candidate.Source: Int] = [.openTab: 2, .bookmark: 3, .history: 4, .readingList: 2]
        let scored: [(candidate: Candidate, score: Double)] = candidates.map { ($0, score(text, $0, now: now)) }
        let ranked = scored.filter { $0.score > 0 }.sorted { a, b in
            if a.candidate.source != b.candidate.source { return a.candidate.source.rawValue < b.candidate.source.rawValue }
            if a.candidate.picks != b.candidate.picks { return a.candidate.picks > b.candidate.picks }
            return a.score > b.score
        }
        var counts: [Candidate.Source: Int] = [:]
        // A URL open in a tab is offered as "Switch to Tab" only.
        for (candidate, _) in ranked {
            let key = BookmarkStore.key(candidate.url)
            guard counts[candidate.source, default: 0] < caps[candidate.source, default: 0], seen.insert(key).inserted else { continue }
            counts[candidate.source, default: 0] += 1
            let title = candidate.title.isEmpty ? URLText.display(candidate.url) : candidate.title
            switch candidate.source {
            case .openTab: result.append(Suggestion(kind: .openTab, title: title, url: candidate.url, tabID: candidate.tabID))
            case .bookmark: result.append(Suggestion(kind: .bookmark, title: title, url: candidate.url))
            case .history: result.append(Suggestion(kind: .history, title: title, url: candidate.url, visits: candidate.visits, lastVisit: candidate.lastVisit))
            case .readingList: result.append(Suggestion(kind: .readingList, title: title, url: candidate.url))
            }
        }
        return result
    }

    /// The text to show inline after what was typed (nil: the top hit's address doesn't
    /// start with it). "app" + apple.com → "le.com".
    static func inlineCompletion(typed: String, url: URL) -> String? {
        let address = addressPrefix(typed)
        let display = URLText.display(url)
        guard !address.isEmpty, display.lowercased().hasPrefix(address), display.count > address.count else { return nil }
        return String(display.dropFirst(address.count))
    }
}
