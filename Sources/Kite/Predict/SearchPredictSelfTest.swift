#if DEBUG
import AppKit
import WebKit

/// Self-test of search prediction (owner: search prediction): the 24 features, the
/// statistics (decay, bound, hashed keys), the rule scorer, the decision rule, pauses and
/// sessions (snapshots, labels, abandoned bars, private windows, Efficiency), a simulated user
/// whose habits the net must learn better than the rules (gate, θ, never-regress, schema),
/// the training schedule, forgetting, the per-keystroke cost, and end to end in both
/// layouts' bars against a loopback server with the real SuggestionEngine and Preloader.
///
/// Run invisibly (debug app bundle, own data dir):
///   Kite -KiteBackground YES -KiteDataDir <dir> -KiteSearchPredictSelfTest YES
/// Prints "  ok   …" / "  FAIL …" lines, "  time …" / "  ..   …" notes and
/// "SEARCH PREDICT SELFTEST: n passed, m failed"; exits 0 only when nothing failed. Every
/// default it changes (performance mode, counters, search suggestions, layout) is put back.
/// Delays are injected (a manual scheduler and clock) except in the end-to-end part, whose
/// pauses are shortened to 50 ms.
@MainActor
enum SearchPredictSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteSearchPredictSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        let defaults = UserDefaults.standard
        let keys = [PerformanceMode.defaultsKey, "searchSuggestions", "interface"] + Predict.Counter.allCases.map(\.key)
        let saved = keys.map { defaults.object(forKey: $0) }
        let runner = Runner(app)
        let finish = { (reason: String?) in
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
            if let reason { runner.check(false, reason) }
            print("SEARCH PREDICT SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 300) { MainActor.assumeIsolated { finish("timed out") } }
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { MainActor.assumeIsolated { finish("terminated") } }
        term.resume()
        Runner.signalSource = term
        Task { @MainActor in
            await runner.run()
            finish(nil)
        }
    }

    /// The predictor's outside world, under the test's control.
    @MainActor final class Fake {
        final class Entry {
            let delay: TimeInterval
            /// `now` when it was scheduled + `delay` (the typing bench runs a clock of its own).
            let due: Date
            let work: @MainActor @Sendable () -> Void
            var cancelled = false
            var fired = false
            init(_ delay: TimeInterval, due: Date, _ work: @escaping @MainActor @Sendable () -> Void) { self.delay = delay; self.due = due; self.work = work }
        }
        var calls: [(urls: [URL], loadFirst: Bool, isSearch: Bool, loads: [Bool])] = []
        var ended = 0
        var entries: [Entry] = []
        var now = Date()
        var idle: TimeInterval = 0
        var lowPower = false

        func fire(_ entry: Entry?) {
            guard let entry, !entry.cancelled, !entry.fired else { return }
            entry.fired = true
            entry.work()
        }

        var environment: SearchPredictor.Environment {
            SearchPredictor.Environment(
                preloadPages: { [unowned self] urls, _, loads, searches in self.calls.append((urls, loads.first ?? false, searches.first ?? false, loads)) },
                typingEnded: { [unowned self] _ in self.ended += 1 },
                schedule: { [unowned self] delay, work in
                    let entry = Entry(delay, due: self.now.addingTimeInterval(delay), work)
                    self.entries.append(entry)
                    return { entry.cancelled = true }
                },
                now: { [unowned self] in self.now },
                idleSeconds: { [unowned self] in self.idle },
                lowPower: { [unowned self] in self.lowPower })
        }
    }

    @MainActor private final class Runner {
        static var signalSource: DispatchSourceSignal?
        let app: AppDelegate
        var passed = 0, failed = 0
        init(_ app: AppDelegate) { self.app = app }

        let fake = Fake()
        var predictor: SearchPredictor { SearchPredictor.shared }
        var model = BrowserModel(isPrivate: false)
        var outcomes: [SearchNet.Outcome?] = []
        var server: SelfTestHTTPServer!
        var port: UInt16 = 0
        /// typingEnded calls in the end-to-end part.
        var ended = 0
        /// When the simulated user's first training ran (the schedule is checked against it).
        var trainedAt = Date()

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name)") }
            fflush(stdout)
        }

        func note(_ text: String) { print("  ..   \(text)"); fflush(stdout) }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if condition() { return true }; await sleep(0.01) }
            return condition()
        }

        // MARK: Rows

        func searchURL(_ text: String) -> URL {
            URL(string: "https://search.example/?q=" + (text.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? text))!
        }
        func search(_ text: String, typed: Bool = false) -> Suggestion {
            Suggestion(kind: .search, title: text, subtitle: typed ? "Search" : "", url: searchURL(text))
        }
        func history(_ url: String, _ title: String = "", visits: Int, last: Date? = nil) -> Suggestion {
            Suggestion(kind: .history, title: title, subtitle: "", url: URL(string: url), visits: visits, lastVisit: last ?? fake.now)
        }
        func typedURL(_ text: String) -> Suggestion {
            Suggestion(kind: .url, title: text, subtitle: "Open", url: URLFixup.url(from: text))
        }

        func date(day: Int, hour: Int, minute: Int = 0) -> Date {
            var parts = DateComponents()
            parts.year = 2026
            parts.month = 11
            parts.day = 2 + day
            parts.hour = hour
            parts.minute = minute
            return Calendar.current.date(from: parts)!
        }

        /// Types each text with its rows, then opens `commit` (nil: leaves the rows open).
        func session(_ steps: [(String, [Suggestion])], commit: Suggestion?, in model: BrowserModel? = nil) {
            let model = model ?? self.model
            for (typed, rows) in steps { SearchPredictor.barChanged(rows, typed: typed, in: model) }
            if let commit { SearchPredictor.barCommitted(commit, in: model) }
        }

        var directoryFiles: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: Predict.directory.path)) ?? []).sorted()
        }

        var sampleRows: Int { predictor.filesForTesting.samplesForTesting().rows }

        /// Mode change through the real preference (Predict tells its observers).
        func setMode(_ mode: PerformanceMode) { Preferences.shared.performanceMode = mode }

        func forget() async {
            Predict.forget()
            predictor.filesForTesting.drainForTesting()
            await sleep(0.02)
        }

        func statsLoaded() async -> Bool { await until(3) { self.predictor.statsForTesting != nil } }

        // MARK: Run

        func run() async {
            await sleep(0.3)   // Predict.start (deferred services) has run
            Preferences.shared.searchSuggestions = false   // never the real network
            setMode(.efficiency)
            SearchPredictor.start()
            SearchPredictor.barChanged([search("gi", typed: true)], typed: "gi", in: model)
            check(!SearchPredictor.existsForTesting, "a launch in Efficiency: no predictor is made, also when a bar is used")
            setMode(.performance)
            check(SearchPredictor.existsForTesting, "switching to Performance makes it, before any bar is used")
            let process = ProcessInfo.processInfo
            guard Predict.allowed else {
                check(false, "Predict.allowed in Performance (low power \(process.isLowPowerModeEnabled), thermal \(process.thermalState.rawValue); a constrained or expensive network also stops it)")
                return
            }
            predictor.environment = fake.environment
            predictor.onTrained = { [unowned self] outcome in self.outcomes.append(outcome) }
            fake.now = date(day: 0, hour: 12)
            await forget()

            features()
            statistics()
            rules()
            thresholds()
            await efficiencyDoesNothing()
            await privateDoesNothing()
            await pauses()
            await typingBench()
            await snapshots()
            await picksAndSessions()
            calibrationOnLoads()
            await simulatedUser()
            await crafted()
            await forgetting()
            await hashedFiles()
            await timing()
            await endToEnd()
        }

        // MARK: Features

        func expect(_ got: [Float], _ want: [Float], _ name: String) {
            let bad = zip(got, want).enumerated().filter { abs($0.element.0 - $0.element.1) > 1e-5 }.map { "#\($0.offset) \($0.element.0)≠\($0.element.1)" }
            check(got.count == want.count && bad.isEmpty, name + (bad.isEmpty ? "" : " (\(bad.joined(separator: ", ")))"))
        }

        func features(of rows: [Suggestion], typed raw: String, at now: Date, tabHost: String? = nil,
                      stats: SearchPredictorStats? = nil) -> (SearchFeatures.Typed, [SearchFeatures.Candidate], [[Float]]) {
            let typed = SearchFeatures.Typed(raw)
            let candidates = SearchFeatures.candidates(from: rows, typed: typed)
            let time = SearchTime(now)
            let total = stats.map { $0.values($0.key(.prefix, typed.prefix), day: time.day)[0] } ?? 0
            let out = candidates.map { candidate -> [Float] in
                var f = [Float](repeating: -9, count: SearchFeatures.count)
                f.withUnsafeMutableBufferPointer {
                    SearchFeatures.fill($0.baseAddress!, candidate, typed: typed, time: time, now: now, tabHost: tabHost, stats: stats, prefixTotal: total)
                }
                return f
            }
            return (typed, candidates, out)
        }

        func features() {
            let saturday = date(day: 26, hour: 13, minute: 30)   // Sat 28 Nov 2026, 13:30
            check(Calendar.current.isDateInWeekend(saturday) && SearchTime(saturday).block == 4, "test clock: a Saturday, 13:30 is block 4")
            let rows = [
                search("git", typed: true),
                history("https://www.github.com/", "GitHub: Let's build", visits: 999, last: saturday.addingTimeInterval(-72 * 3_600)),
                Suggestion(kind: .history, title: "Docs", subtitle: "", url: URL(string: "https://docs.example.com/git/intro?x=1"), visits: 0, lastVisit: saturday),
                search("git tutorial"),
                Suggestion(kind: .openTab, title: "Some Git page", subtitle: "Switch to Tab", url: URL(string: "https://example.org/page")),
                Suggestion(kind: .command, title: "git command", subtitle: "", url: nil, action: {}),
                search("github desktop"),
            ]
            let (typed, candidates, f) = features(of: rows, typed: "  Git ", at: saturday, tabHost: "github.com")
            check(typed.text == "git" && typed.bare == "git" && typed.length == 3 && typed.prefix == "git" && !typed.isURL, "typed text: trimmed, lowercased, not a URL")
            check(candidates.map(\.kind) == [.typedSearch, .history, .history, .suggestion, .openTab, .suggestion],
                  "candidates: typed search, history ×2, suggestion, open tab, suggestion; the command is left out")
            check(candidates.map(\.rank) == [0, 0, 1, 0, 0, 1], "rank within each source list")
            check(candidates[1].key == "u:https://github.com" && candidates[0].key == "s:git" && candidates[3].key == "s:git tutorial",
                  "identity keys: normalised URL (no www., no trailing /), search query")
            let sinH = Float(sin(2 * Double.pi * 13.5 / 24)), cosH = Float(cos(2 * Double.pi * 13.5 / 24))
            let weekend: Float = 2.0 / 7
            let visits999 = Float(log1p(999.0) / log1p(1000.0))
            // Schema 2 adds 24–28 (rules' pick, pick recency, streak, site prior and its flag):
            // github.com is the rules' pick; the rest is 0 without statistics, session or prior
            // (their own checks: -KiteSearchNetSelfTest).
            let none5: [Float] = [0, 0, 0, 0, 0]
            expect(f[1], [0.15, 0.3, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, visits999, 0, Float(exp(-1.0)), 0, 0, 0.125, weekend, sinH, cosH, 1, 1, 1, 1, 0, 0, 0, 0],
                   "history github.com: all 29 features (prefixes, word start, kind, visits, 72 h recency e⁻¹, priors, time, same host, completion, the rules' pick)")
            expect(f[0], [0.15, 1, 0, 0, 1, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0.125, weekend, sinH, cosH, 1, 0, 1] + none5,
                   "search as typed: host features 0 for a search, typed/text 1, completion of itself")
            expect(f[2], [0.15, 0.1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0.2, 0, 0, 1, 0, 0, 0.125, weekend, sinH, cosH, 1, 0, 0] + none5,
                   "history docs…/git/intro?x=1: only a substring of the URL, rank 1 → 0.2, visited now → 1")
            expect(f[3], [0.15, 0.25, 0, 0, 1, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0.125, weekend, sinH, cosH, 1, 0, 1] + none5,
                   "suggestion \"git tutorial\": kind, word start, completion")
            expect(f[4], [0.15, 3.0 / 16, 0, 0, 1, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0.125, weekend, sinH, cosH, 1, 0, 0] + none5,
                   "open tab: kind 10, title word start")
            check(f[5][11] == 0.2, "second suggestion: rank 1 → 0.2")

            // Bounds and the other branches.
            let wednesday = date(day: 30, hour: 7)   // Wed 2 Dec 2026, 07:00
            let many = (0..<7).map { history("https://h\($0).example/", visits: 5_000) }
            let long = "https://www.abcdefghijklmnopqrstuvwxyz"
            let (typed2, candidates2, g) = features(of: [typedURL(long)] + many, typed: long, at: wednesday)
            check(typed2.isURL && typed2.bare == "abcdefghijklmnopqrstuvwxyz" && candidates2[0].kind == .typedURL,
                  "a typed URL: scheme and www. dropped for comparisons")
            check(g[0][0] == 1 && g[7][11] == 1 && g[1][12] == 1, "bounds: typed length 38/20 → 1, rank 6/5 → 1, 5,000 visits → 1")
            check(g.allSatisfy { $0[1] >= 0 && $0[1] <= 1 } && g[1][1] == 1, "typed longer than the candidate: typed/text clamped to 1")
            check(g[0][21] == 0 && g[0][18] == Float(5.0 / 7) && g[0][17] == 0.125, "a weekday: weekend 0, part-of-week prior 5/7")
            check(abs(g[0][19] - Float(sin(2 * Double.pi * 7 / 24))) < 1e-6 && abs(g[0][20] - Float(cos(2 * Double.pi * 7 / 24))) < 1e-6, "hour 7: sin, cos")
            check(g.allSatisfy { row in row.enumerated().allSatisfy { i, v in (i == 19 || i == 20) ? (v >= -1 && v <= 1) : (v >= 0 && v <= 1) } },
                  "every feature in [0, 1] (19, 20 in [−1, 1])")

            let keyword = features(of: [search("cats", typed: true), search("cats and dogs")], typed: ":g cats", at: wednesday)
            check(!keyword.0.isURL && keyword.0.query == "cats" && keyword.1.map(\.kind) == [.typedSearch, .suggestion],
                  "a keyword search (\":g cats\") is a search for its query")

            // The command bar's inline completion (a .url row that is not the typed text) is a
            // history hit and borrows its host's visits; so does the omnibox's completed root.
            let completion = Suggestion(kind: .url, title: "github.com", subtitle: "Open", url: URL(string: "https://github.com"))
            let root = Suggestion(kind: .history, title: "github.com", subtitle: "", url: URL(string: "https://github.com/"))
            for row in [completion, root] {
                let hits = SearchFeatures.candidates(from: [row, history("https://github.com/a", visits: 2, last: wednesday),
                                                            history("https://github.com/b", visits: 3, last: saturday)],
                                                     typed: SearchFeatures.Typed("gi"))
                check(hits.count == 3 && hits[0].kind == .history && hits[0].visits == 5 && hits[0].lastVisit == wednesday,
                      "a completed host (\(row.kind)) without its own visits: its host's (sum 5, latest visit)")
            }
            let merged = SearchFeatures.candidates(from: [typedURL("github.com"), history("https://www.github.com/", "GitHub", visits: 9, last: wednesday)],
                                                   typed: SearchFeatures.Typed("github.com"))
            check(merged.count == 1 && merged[0].kind == .history && merged[0].visits == 9 && merged[0].url.absoluteString == "https://github.com",
                  "a typed URL that is in history is one candidate: visited, with the URL Return opens")

            // Statistics features: 3 picks of github.com after "git" on Saturday afternoons, 1 of a suggestion.
            var stats = SearchPredictorStats(salt: 42)
            let time = SearchTime(saturday)
            for _ in 0..<3 { stats.recordPick("u:https://github.com", prefixes: ["git"], time: time) }
            stats.recordPick("s:git tutorial", prefixes: ["git"], time: time)
            let s = features(of: rows, typed: "git", at: saturday, tabHost: nil, stats: stats).2
            let picks3 = Float(log1p(3.0)), picks1 = Float(log1p(1.0))
            expect(Array(s[1][13...18]), [picks3 / Float(log1p(200.0)), Float(exp(-1.0)), 0.75, picks3 / Float(log1p(50.0)), (3 + 0.125) / 4, (3 + Float(2.0 / 7)) / 4],
                   "statistics: picks, prefix share 3/4, prefix picks, 3-hour block and weekend shares (smoothed)")
            expect(Array(s[3][13...18]), [picks1 / Float(log1p(200.0)), 0, 0.25, picks1 / Float(log1p(50.0)), (1 + 0.125) / 2, (1 + Float(2.0 / 7)) / 2],
                   "statistics of the other pick: share 1/4")
            let morning = features(of: rows, typed: "git", at: date(day: 26, hour: 8), stats: stats).2
            check(abs(morning[1][17] - 0.125 / 4) < 1e-6, "another 3-hour block: only the smoothing (0.125/4)")
        }

        // MARK: Statistics

        func statistics() {
            var stats = SearchPredictorStats(salt: 7)
            let key = stats.key(.candidate, "u:https://a.example")
            stats.bump(key, day: 100)
            check(abs(stats.values(key, day: 130)[0] - 0.5) < 1e-6 && abs(stats.values(key, day: 160)[0] - 0.25) < 1e-6,
                  "decay: half after 30 days, a quarter after 60")
            stats.bump(key, day: 130)
            check(abs(stats.values(key, day: 130)[0] - 1.5) < 1e-6, "a bump decays the old count first (0.5 + 1)")
            check(stats.key(.candidate, "x") != SearchPredictorStats(salt: 8).key(.candidate, "x")
                  && stats.key(.candidate, "x") != stats.key(.prefix, "x") && stats.key(.pair, "ab", "c") != stats.key(.pair, "a", "bc"),
                  "keys depend on the salt, the kind and where the texts split")

            var bounded = SearchPredictorStats(salt: 7)
            let top = bounded.key(.candidate, "top")
            for _ in 0..<5 { bounded.bump(top, day: 10) }
            for i in 0..<(SearchPredictorStats.maxEntries + 10) { bounded.bump(bounded.key(.candidate, "k\(i)"), day: 10) }
            bounded.evictIfNeeded(day: 10)
            check(bounded.count == SearchPredictorStats.maxEntries * 9 / 10 && bounded.values(top, day: 10)[0] == 5,
                  "bound: over \(SearchPredictorStats.maxEntries) entries the least picked go (to \(bounded.count)); the most picked stays")
            let data = bounded.encoded()
            let decoded = SearchPredictorStats.decode(data, salt: 7)
            check(decoded?.count == bounded.count && decoded?.values(top, day: 10)[0] == 5
                  && data.count == 16 + bounded.count * 56 + 4 + 4 * SearchPredictorStats.Prequential.count,
                  "file round trip (\(data.count / 1024) KB for \(bounded.count) entries)")
            var torn = data
            torn[20] ^= 0xFF
            check(SearchPredictorStats.decode(torn, salt: 7) == nil && SearchPredictorStats.decode(data.prefix(100), salt: 7) == nil,
                  "a damaged or truncated file is not read")
        }

        // MARK: Rules

        func rules() {
            let now = fake.now
            func choose(_ typed: String, _ rows: [Suggestion]) -> (SearchFeatures.RuleChoice, [SearchFeatures.Candidate]) {
                let t = SearchFeatures.Typed(typed)
                let c = SearchFeatures.candidates(from: rows, typed: t)
                return (SearchFeatures.rules(c, typed: t), c)
            }
            let gh = history("https://github.com/", visits: 3, last: now)
            var (r, c) = choose("gi", [search("gi", typed: true), gh])
            check(r.load && !r.isSearch && c[r.top!].url.absoluteString == "https://github.com/", "history prefix hit, 2 characters, 3 visits → load it")
            (r, c) = choose("github.com/ki", [typedURL("github.com/ki"), history("https://github.com/kite", visits: 9, last: now)])
            check(r.load && c[r.top!].kind == .history, "…also when the typed text prefixes the URL (host + path)")
            (r, _) = choose("gi", [search("gi", typed: true), history("https://github.com/", visits: 2, last: now)])
            check(!r.load && r.top == 0, "too few visits (2) → nothing loads; top-1 is the bar's first row")
            (r, _) = choose("g", [search("g", typed: true), history("https://github.com/", visits: 50, last: now)])
            check(!r.load, "too few characters (1) → nothing loads")
            (r, _) = choose("hub", [search("hub", typed: true), history("https://github.com/", visits: 50, last: now)])
            check(r.load && r.isSearch && r.top == 0, "no prefix hit, text not a URL, ≥ 3 characters → the search results page")
            (r, c) = choose("jensen hu", [search("jensen hu", typed: true), search("jensen huang")])
            check(r.load && r.isSearch && c[r.top!].url == searchURL("jensen hu"), "…for exactly the typed text, not a suggestion")
            (r, _) = choose("je", [search("je", typed: true)])
            check(!r.load, "a 2-character search never loads")
            (r, _) = choose("newsite.com", [typedURL("newsite.com")])
            check(!r.load, "a typed-but-unvisited URL never loads early")
            (r, _) = choose("newsite.com", [typedURL("newsite.com"), Suggestion(kind: .openTab, title: "newsite", subtitle: "", url: URL(string: "https://newsite.com"))])
            check(!r.load, "…nor an open tab of it")
            (r, c) = choose(":g cats", [search("cats", typed: true)])
            check(r.load && r.isSearch && c[r.top!].kind == .typedSearch, "a keyword search (\":g cats\") is a search")
        }

        func thresholds() {
            let theta: Float = 0.6
            check(SearchNet.loadsFirst(p1: 0.9, p2: 0.85, theta: theta), "p₁ ≥ 0.8 loads even with p₂ close")
            check(SearchNet.loadsFirst(p1: 0.75, p2: 0.59375, theta: theta), "p₁ ≥ θ with a margin ≥ 0.15 loads")
            // Schema 2: p is calibrated and listwise, p₁ ≥ θ alone decides (schema 1 also wanted a margin ≥ 0.15 or p₁ ≥ 0.8).
            check(SearchNet.loadsFirst(p1: 0.75, p2: 0.609375, theta: theta), "p₁ ≥ θ loads, however close p₂ is")
            check(!SearchNet.loadsFirst(p1: 0.55, p2: 0, theta: theta), "p₁ < θ: no load")
            check(SearchNet.loadsFirst(p1: 0.6, p2: 0, theta: theta) && !SearchNet.loadsFirst(p1: 0.5999, p2: 0, theta: theta), "θ is inclusive")
        }

        // MARK: Modes and windows

        func efficiencyDoesNothing() async {
            await forget()
            setMode(.efficiency)
            let calls = fake.calls.count, entries = fake.entries.count, ended = fake.ended
            let rows = [search("gi", typed: true), history("https://github.com/", visits: 9)]
            session([("g", rows), ("gi", rows)], commit: rows[1])
            SearchPredictor.barClosed(in: model)
            predictor.filesForTesting.drainForTesting()
            await sleep(0.05)
            check(fake.calls.count == calls && fake.ended == ended && fake.entries.count == entries,
                  "Efficiency: no call reaches the Preloader, no timer")
            check(directoryFiles.isEmpty, "Efficiency: no file appears in Predict.directory (\(directoryFiles))")
            check(predictor.statsForTesting == nil && predictor.net == nil, "Efficiency: nothing loaded in memory")
            setMode(.performance)
        }

        func privateDoesNothing() async {
            await forget()
            let privateModel = BrowserModel(isPrivate: true)
            let calls = fake.calls.count, entries = fake.entries.count
            let rows = [search("gi", typed: true), history("https://github.com/", visits: 9)]
            session([("g", rows), ("gi", rows)], commit: rows[1], in: privateModel)
            SearchPredictor.barClosed(in: privateModel)
            predictor.filesForTesting.drainForTesting()
            await sleep(0.05)
            check(fake.calls.count == calls && fake.entries.count == entries && predictor.decision == nil,
                  "private window: nothing predicted, no timer")
            check(directoryFiles.isEmpty, "private window: no sample, no statistics, no file (\(directoryFiles))")

            let agentModel = BrowserModel(isPrivate: false)
            agentModel.newTab(url: nil).agentClient = "test"
            session([("g", rows), ("gi", rows)], commit: rows[1], in: agentModel)
            predictor.filesForTesting.drainForTesting()
            check(fake.calls.count == calls && fake.entries.count == entries && directoryFiles.isEmpty, "an agent's tab: nothing either")
        }

        // MARK: Pauses

        /// Types `typed`; returns the pause entry it scheduled (nil: acted at once or nothing).
        @discardableResult
        func type(_ typed: String, _ rows: [Suggestion]) -> Fake.Entry? {
            let before = fake.entries.count
            SearchPredictor.barChanged(rows, typed: typed, in: model)
            return fake.entries.dropFirst(before).last
        }

        func pauses() async {
            check(SearchPredictor.Timings().pagePause[.performance] == 0 && SearchPredictor.Timings().searchPause[.performance] == 0,
                  "shipped: no pause after a keystroke (the owner's rule, Dec 11)")
            // The pause mechanism stays (a pause set by hand): tested with the old 50 / 100 ms.
            let savedTimings = predictor.timings
            defer { predictor.timings = savedTimings }
            predictor.timings.pagePause = [.performance: 0.05]
            predictor.timings.searchPause = [.performance: 0.1]
            let gh = history("https://github.com/", visits: 5)
            func rows(_ t: String) -> [Suggestion] { [search(t, typed: true), gh, history("https://gitlab.com/", visits: 4)] }
            var entry = type("gi", rows("gi"))
            check(entry?.delay == 0.05 && predictor.lastPause == 0.05 && fake.calls.isEmpty,
                  "history hit (rules until the net has earned its place): waits 50 ms after the keystroke")
            fake.fire(entry)
            check(fake.calls.last.map { $0.urls.map(\.absoluteString) == ["https://github.com/", "https://search.example/?q=gi", "https://gitlab.com/"] && $0.loads == [true, true, true] && !$0.isSearch } ?? false,
                  "…then the top 3 (the rules' order) load")
            let first = type("git", rows("git"))
            let second = type("gith", rows("gith"))
            check(first?.cancelled == true && second?.delay == 0.05, "a new keystroke cancels the pause and starts it again")
            fake.fire(second)
            let calls = fake.calls.count
            fake.fire(type("gith", rows("gith")))
            check(fake.calls.count == calls, "the same decision again: no new call (the engine keeps its page)")
            entry = type("githu", [search("githu", typed: true)])
            check((entry?.delay).map { abs($0 - 0.1) < 1e-9 } ?? false, "search results page: 100 ms")
            fake.fire(entry)
            check(fake.calls.last.map { $0.urls == [searchURL("githu")] && $0.loadFirst && $0.isSearch } ?? false,
                  "a changed #1 is a new call: the search results page for the typed text")
            fake.now += 0.06
            entry = type("githu", [search("githu", typed: true), search("github")])
            check((entry?.delay).map { abs($0 - 0.04) < 1e-6 } ?? false, "a later stage for the same text does not restart the pause (40 ms left)")
            let ended = fake.ended
            SearchPredictor.barClosed(in: model)
            check(fake.ended == ended + 1 && entry?.cancelled == true, "the bar closes: typingEnded, the pending pause is cancelled")
            entry = type("x", [search("x", typed: true)])
            SearchPredictor.barClosed(in: model)
            check(fake.ended == ended + 1, "a session that loaded nothing: no typingEnded")
            fake.fire(entry)

            fake.fire(type("gi", rows("gi")))
            entry = type("g", rows("g"))
            let calls2 = fake.calls.count
            fake.fire(entry)
            check(fake.calls.count == calls2 + 1 && fake.calls.last?.urls.contains(URL(string: "https://github.com/")!) == true,
                  "new text: a new call at once (the engine drops the guesses it no longer lists, keeps the others)")
            SearchPredictor.barClosed(in: model)
            entry = type("g", rows("g"))
            check(entry?.delay == 0.05, "#1 loads nothing: the page pause")
            fake.fire(entry)
            check(fake.calls.last.map { $0.loads == [false, true, true] && $0.urls.count == 3 } ?? false,
                  "…the 1-character search is not loaded, the history guesses are")
            SearchPredictor.barClosed(in: model)
        }


        // MARK: Typing bench

        /// Simulated typing in the address bar with the rules (how every user starts): 600
        /// sessions over 16 visited sites with shared prefixes (g…: google, github, gmail,
        /// gitlab) and searches. Keys every 160 ms (median, log-normal), history rows 15 ms
        /// after each key, Return 300 ms (median) after the last key; the user types until the
        /// site they want is the inline completion. Per variant of the pauses: how often the
        /// opened page was already loading hidden at Return (hit), how far ahead (lead), the
        /// time saved per commit for a page that takes 600 ms, and hidden loads never used.
        func typingBench() async {
            await forget()
            setMode(.performance)
            final class Engine { var current: URL?; var since = Date(); var loads = 0, wasted = 0, searches = 0 }
            let sites: [(host: String, visits: Int)] = [
                ("google.com", 60), ("github.com", 40), ("gmail.com", 30), ("gitlab.com", 6), ("youtube.com", 50), ("yahoo.com", 4),
                ("reddit.com", 30), ("news.ycombinator.com", 25), ("nytimes.com", 8), ("netflix.com", 12), ("wikipedia.org", 20),
                ("weather.com", 5), ("amazon.com", 15), ("apple.com", 10), ("stackoverflow.com", 25), ("slack.com", 9),
            ]
            let words = ["swift", "weather", "budapest", "news", "github", "recipe", "train", "apple", "music", "async",
                         "concurrency", "kite", "browser", "map", "cinema", "football", "nvidia", "stock", "gift", "yoga"]
            let savedTimings = predictor.timings, savedEnvironment = predictor.environment
            defer { predictor.timings = savedTimings; predictor.environment = savedEnvironment }
            func rows(_ typed: String) -> [Suggestion] {
                let head = URLFixup.url(from: typed) != nil && !typed.contains(" ") ? typedURL(typed) : search(typed, typed: true)
                let hits = sites.filter { $0.host.hasPrefix(typed) }.sorted { $0.visits > $1.visits }.prefix(5)
                return [head] + hits.map { history("https://\($0.host)/", $0.host, visits: $0.visits, last: fake.now) }
            }
            func advance(to end: Date) {
                while let next = fake.entries.filter({ !$0.cancelled && !$0.fired && $0.due <= end }).min(by: { $0.due < $1.due }) {
                    fake.now = next.due
                    fake.fire(next)
                }
                fake.now = end
            }
            func run(_ name: String, page: TimeInterval, search searchPause: TimeInterval) {
                predictor.timings.pagePause = [.performance: page]
                predictor.timings.searchPause = [.performance: searchPause]
                let engine = Engine()
                var environment = fake.environment
                environment.preloadPages = { [unowned self] urls, _, loads, searches in
                    let isSearch = searches.first ?? false
                    guard let first = urls.first, loads.first == true else { return }
                    guard engine.current?.absoluteString != first.absoluteString else { return }
                    if engine.current != nil { engine.wasted += 1 }
                    engine.current = first
                    engine.since = self.fake.now
                    engine.loads += 1
                    if isSearch { engine.searches += 1 }
                }
                environment.typingEnded = { _ in }
                predictor.environment = environment
                var random = TinyNet.Random(seed: 42)
                func uniform() -> Double { Double(random.nextFloat()) }
                func logNormal(_ median: Double, _ sigma: Double) -> Double {
                    let z = (-2 * log(max(uniform(), 1e-7))).squareRoot() * cos(2 * Double.pi * uniform())
                    return median * exp(sigma * z)
                }
                let totalVisits = sites.reduce(0) { $0 + $1.visits }
                var t = date(day: 300, hour: 10)
                var commits = 0, hits = 0, leads: [Double] = [], saved = 0.0, keys = 0
                for _ in 0..<600 {
                    t += 20
                    advance(to: t)
                    fake.entries.removeAll { $0.fired || $0.cancelled }
                    var steps: [String] = []
                    let commit: Suggestion
                    let opened: URL
                    if uniform() < 0.65 {
                        var pick = Int(uniform() * Double(totalVisits))
                        let site = sites.first { pick -= $0.visits; return pick < 0 } ?? sites[0]
                        let host = Array(site.host)
                        var n = 1
                        while n < host.count {
                            let typed = String(host[0..<n])
                            if n >= 2, rows(typed).dropFirst().first?.url?.host == site.host { break }
                            n += 1
                        }
                        if uniform() < 0.3 { n = min(host.count, n + 1 + Int(uniform() * 2)) }
                        steps = (1...n).map { String(host[0..<$0]) }
                        commit = history("https://\(site.host)/", site.host, visits: site.visits, last: fake.now)
                        opened = commit.url!
                    } else {
                        let query = (0..<(1 + Int(uniform() * 2))).map { _ in words[Int(uniform() * Double(words.count))] }.joined(separator: " ")
                        let chars = Array(query)
                        steps = (1...chars.count).map { String(chars[0..<$0]) }
                        commit = search(query, typed: true)
                        opened = commit.url!
                    }
                    for (i, typed) in steps.enumerated() {
                        if i > 0 { t += max(0.04, logNormal(0.16, 0.45)) }
                        advance(to: t)
                        keys += 1
                        let all = rows(typed)
                        SearchPredictor.barChanged(Array(all.prefix(1)), typed: typed, in: model)
                        advance(to: t + 0.015)
                        SearchPredictor.barChanged(all, typed: typed, in: model)
                    }
                    t += max(0.08, logNormal(0.3, 0.4))
                    advance(to: t)
                    commits += 1
                    if engine.current?.absoluteString == opened.absoluteString {
                        hits += 1
                        let lead = t.timeIntervalSince(engine.since)
                        leads.append(lead)
                        saved += min(lead, 0.6)
                    } else if engine.current != nil {
                        engine.wasted += 1
                    }
                    engine.current = nil
                    SearchPredictor.barCommitted(commit, in: model)
                }
                leads.sort()
                let median = leads.isEmpty ? 0 : leads[leads.count / 2]
                note("typing bench, \(name) (page \(Int(page * 1000)) ms, search \(Int(searchPause * 1000)) ms): hit \(hits * 100 / commits) % of \(commits) commits, median lead \(Int(median * 1000)) ms, saved \(Int(saved / Double(commits) * 1000)) ms per commit (600 ms page), \(engine.loads) hidden loads (\(engine.searches) search pages), \(engine.wasted) unused (\(engine.wasted * 100 / max(1, engine.loads)) %)")
            }
            // Measured (debug build): 150 ms (before) hit 79 %, lead 175 ms, saved 166 ms, 252 of 729
            // loads unused; 50 ms: 81 %, 267 ms, 239 ms, 274 of 763; 0: 81 %, 301 ms, 259 ms, 274 of
            // 763. A 200 ms search pause: 91 % but 593 search pages instead of 262 (rule 8), 48 % unused.
            run("as shipped", page: savedTimings.pagePause[.performance] ?? 0.05, search: savedTimings.searchPause[.performance] ?? 0.3)
            run("page 150 ms (before)", page: 0.15, search: 0.3)
            run("page 0", page: 0, search: 0.3)
            run("search 200 ms", page: 0.05, search: 0.2)
            SearchPredictor.barClosed(in: model)
            await forget()
        }

        // MARK: Snapshots

        func snapshots() async {
            await forget()
            fake.idle = 0
            func rows(_ typed: String, _ count: Int) -> [Suggestion] {
                [search(typed, typed: true)] + (1..<count).map { history("https://snap.example/\($0)", visits: 1) }
            }
            let pick = history("https://snap.example/1", visits: 1)
            session([("a", rows("a", 2)), ("ab", rows("ab", 3)), ("abc", rows("abc", 4)), ("abcd", rows("abcd", 5))], commit: pick)
            var samples = predictor.filesForTesting.samplesForTesting()
            // Schema 2: every distinct typed text of the session (schema 1: the last 3).
            check(samples.rows == 2 + 3 + 4 + 5, "a commit logs every distinct typed text's candidates, one row each (\(samples.rows))")
            func column(_ c: Int, _ range: Range<Int>) -> [Float] { range.map { samples.values[$0 * SearchNet.width + c] } }
            let all = 0..<samples.rows
            check(column(SearchNet.Column.label, all).reduce(0, +) == 4, "label 1 for the opened candidate in each snapshot, 0 for the others")
            check(column(SearchNet.Column.ruleTop, all).reduce(0, +) == 4, "one rule top-1 per snapshot")
            check(SearchNet.snapshots(in: samples, rows: all).map(\.count) == [2, 3, 4, 5], "rows grouped by snapshot")
            check(Set(column(SearchNet.Column.commit, all)).count == 1 && SearchNet.commits(in: samples) == 1, "one commit")
            check(await statsLoaded(), "statistics loaded (and the pick made while loading was kept)")

            session([("x", rows("x", 2)), ("xy", rows("xy", 3)), ("x", rows("x", 2))], commit: pick)
            samples = predictor.filesForTesting.samplesForTesting()
            check(samples.rows == 14 + 3 + 2, "a text typed again counts once, as the newest (\(samples.rows - 14) rows)")
            check(SearchNet.commits(in: samples) == 2, "…second commit")

            // Schema 2: an abandoned bar after ≥ 2 characters logs its snapshots with nothing opened
            // (schema 1 logged nothing); one character, or a command run, still logs nothing.
            session([("q", rows("q", 3)), ("qu", rows("qu", 3))], commit: nil)
            SearchPredictor.barClosed(in: model)
            let abandoned = predictor.filesForTesting.samplesForTesting()
            check(abandoned.rows == samples.rows + 6 && (samples.rows..<abandoned.rows).allSatisfy { abandoned.values[$0 * SearchNet.width + SearchNet.Column.label] == 0 },
                  "an abandoned bar after 2 characters logs its snapshots, nothing labelled (\(abandoned.rows - samples.rows) rows)")
            session([("q", rows("q", 3))], commit: nil)
            SearchPredictor.barClosed(in: model)
            session([("q", rows("q", 3)), ("qu", rows("qu", 3))], commit: nil)
            SearchPredictor.barCommitted(Suggestion(kind: .command, title: "Quit", subtitle: "", url: nil, action: {}), in: model)
            check(predictor.filesForTesting.samplesForTesting().rows == abandoned.rows, "one character abandoned, or a command run, logs nothing")
        }

        /// What is learned from a pick: a tab switch is not a page load, deleted or half-composed
        /// text is not what was typed.
        func picksAndSessions() async {
            await forget()
            fake.idle = 0
            let page = URL(string: "https://tabs.example/")!
            let openTab = Suggestion(kind: .openTab, title: "Tabs", subtitle: "Switch to Tab", url: page, tab: model.newTab(url: nil, select: false))
            func rows(_ typed: String) -> [Suggestion] { [search(typed, typed: true), history("https://tabs.example/", "Tabs", visits: 5), openTab] }
            func labelled(_ samples: Trainer.Samples, from first: Int) -> [(history: Bool, tab: Bool)] {
                (first..<samples.rows).filter { samples.values[$0 * SearchNet.width + SearchNet.Column.label] == 1 }
                    .map { (samples.values[$0 * SearchNet.width + 9] == 1, samples.values[$0 * SearchNet.width + 10] == 1) }
            }
            let candidates = SearchFeatures.candidates(from: rows("ta"), typed: SearchFeatures.Typed("ta"))
            check(Set(candidates.map(\.key)).count == candidates.count && candidates.contains { $0.kind == .openTab && $0.key.hasPrefix("t:") },
                  "\"Switch to Tab\" has a key of its own, not the page's")
            session([("ta", rows("ta")), ("tab", rows("tab"))], commit: openTab)
            var samples = predictor.filesForTesting.samplesForTesting()
            var picked = labelled(samples, from: 0)
            check(picked.count == 2 && picked.allSatisfy { $0.tab && !$0.history },
                  "picking the tab labels the tab row only: the page's row is not learned as a load (\(picked.count) labels)")
            var before = samples.rows
            session([("ta", rows("ta")), ("tab", rows("tab"))], commit: history("https://tabs.example/", "Tabs", visits: 5))
            samples = predictor.filesForTesting.samplesForTesting()
            picked = labelled(samples, from: before)
            check(picked.count == 2 && picked.allSatisfy { $0.history && !$0.tab }, "picking the page labels the page row only")

            // The text was deleted: nothing typed before it is credited to the next pick, and no load is pending for it.
            before = samples.rows
            fake.entries.removeAll()
            let savedPauses = predictor.timings
            predictor.timings.pagePause = [.performance: 0.05]   // pauses set by hand (shipped: none)
            predictor.timings.searchPause = [.performance: 0.1]
            defer { predictor.timings = savedPauses }
            session([("gi", rows("gi")), ("git", rows("git"))], commit: nil)
            let pending = fake.entries.filter { !$0.cancelled && !$0.fired }.count
            SearchPredictor.barChanged([], typed: "", in: model)
            check(pending > 0 && fake.entries.allSatisfy { $0.cancelled || $0.fired }, "deleting the text cancels the load that was waiting for a pause")
            SearchPredictor.barCommitted(openTab, in: model)
            check(predictor.filesForTesting.samplesForTesting().rows == before, "…and a pick after it logs nothing of the deleted text")

            // An input method is composing: the fragments are neither acted on nor logged.
            fake.entries.removeAll()
            let calls = fake.calls.count
            SearchPredictor.isComposing = { true }
            session([("k", rows("k")), ("ky", rows("ky"))], commit: nil)
            check(fake.entries.isEmpty && fake.calls.count == calls, "text still being composed (input method) starts no load")
            SearchPredictor.isComposing = { false }
            SearchPredictor.barCommitted(history("https://tabs.example/", "Tabs", visits: 5), in: model)
            check(predictor.filesForTesting.samplesForTesting().rows == before, "…and is not logged")
            SearchPredictor.isComposing = { (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() ?? false }
            SearchPredictor.barClosed(in: model)
        }

        /// θ is calibrated on top picks that would load hidden; an open tab, a typed URL or a
        /// short search on top says nothing about loads.
        func calibrationOnLoads() {
            func evaluate(tabRight: Bool) -> SearchNet.Evaluation {
                var values: [Float] = []
                var probabilities: [Float] = []
                for snapshot in 0..<20 {
                    let tabOnTop = snapshot < 10
                    for top in [true, false] {
                        var row = [Float](repeating: 0, count: SearchNet.width)
                        row[0] = 5.0 / 20
                        row[top && tabOnTop ? 10 : 9] = 1   // kind: open tab / history
                        row[SearchNet.Column.label] = top && (tabOnTop == tabRight) ? 1 : 0
                        row[SearchNet.Column.group] = Float(snapshot)
                        values += row
                        probabilities.append(top ? 0.97 : 0.05)
                    }
                }
                let samples = Trainer.Samples(values: values, rows: 40, inputWidth: SearchFeatures.count, targetWidth: SearchNet.targetWidth)
                return SearchNet.evaluate(probabilities, samples: samples, rows: 0..<40)
            }
            // The net is right exactly where an open tab is on top: no hidden load was right.
            // Schema 2: snapshots where nothing was opened (here the history-topped ones) count for
            // θ (a wasted load) but not for top-1 (schema 1 counted them: 20 snapshots, 50 %).
            let easy = evaluate(tabRight: true)
            check(easy.snapshots == 10 && easy.netTop1 == 1 && easy.loads == 10 && easy.precision == 0 && easy.theta == SearchNet.thetaRange.upperBound,
                  "θ: right picks that never load (open tabs) don't count as right loads (precision \(easy.precision) over \(easy.loads) loads)")
            let real = evaluate(tabRight: false)
            check(real.loads == 10 && real.precision == 1 && real.theta == SearchNet.thetaRange.lowerBound,
                  "θ: …and wrong ones don't count against the loads (precision \(real.precision) over \(real.loads) loads)")
        }

        // MARK: Simulated user

        /// A user with habits: "ne" → news A in the morning, news B in the evening; "jensen hu"
        /// always completes to "jensen huang"; a third of the time something random.
        func simulate(_ commits: Int, seed: UInt64) {
            var random = TinyNet.Random(seed: seed)
            for i in 0..<commits {
                let draw = random.nextFloat()
                let day = i / 4
                if draw < 0.4 {
                    let morning = random.nextFloat() < 0.5
                    fake.now = date(day: day, hour: morning ? 9 : 20, minute: Int(random.next() % 50))
                    let a = history("https://news-a.example/", "News A", visits: 50), b = history("https://news-b.example/", "News B", visits: 40)
                    session([("n", [search("n", typed: true), a, b]), ("ne", [search("ne", typed: true), a, b])], commit: morning ? a : b)
                } else if draw < 0.7 {
                    fake.now = date(day: day, hour: Int(random.next() % 24))
                    func rows(_ t: String) -> [Suggestion] { [search(t, typed: true), search("jensen huang"), search("jensen hughes")] }
                    session([("jen", rows("jen")), ("jensen", rows("jensen")), ("jensen hu", rows("jensen hu"))], commit: search("jensen huang"))
                } else {
                    fake.now = date(day: day, hour: Int(random.next() % 24))
                    let word = String((0..<4).map { _ in Character(UnicodeScalar(UInt8(97 + random.next() % 26))) })
                    let rows = [search(word, typed: true), search(word + " x"), search(word + " y"), history("https://\(word).example/", visits: 1)]
                    session([(String(word.prefix(3)), rows), (word, rows)], commit: rows[Int(random.next() % 4)])
                }
            }
        }

        func simulatedUser() async {
            await forget()
            setMode(.performance)
            fake.idle = 0
            // Trainings only when this part asks (the cadence has its own checks: schedule()).
            predictor.learning.automatic = false
            SearchPredictor.barChanged([search("w", typed: true)], typed: "w", in: model)
            SearchPredictor.barClosed(in: model)
            _ = await statsLoaded()
            _ = await until(2) { self.predictor.trainingDecision() != .notDue }
            let start = Date()
            simulate(400, seed: 7)
            predictor.filesForTesting.drainForTesting()
            let samples = predictor.filesForTesting.samplesForTesting()
            note("simulated 400 commits in \(Int(Date().timeIntervalSince(start) * 1000)) ms: \(samples.rows) rows, \(SearchNet.commits(in: samples)) commits")
            check(SearchNet.commits(in: samples) == 400, "every commit is logged")
            check(!directoryFiles.contains("search.net") && outcomes.isEmpty && predictor.net == nil, "nothing trains until asked (automatic training off here)")

            // One training on the 400 commits (no net yet: from scratch; ≥ 300 real commits: no synthetic rows).
            outcomes = []
            trainedAt = date(day: 150, hour: 12)
            fake.now = trainedAt
            predictor.trainNowForTesting()
            check(await until(60) { !self.outcomes.isEmpty }, "a training runs when asked")
            guard let outcome = outcomes.first ?? nil else { check(false, "training produced a net"); return }
            let e = outcome.evaluation
            note("holdout (\(e.snapshots) snapshots): rules top-1 \(Int(e.ruleTop1 * 100)) %, net top-1 \(Int(e.netTop1 * 100)) %, θ \(e.theta), precision \(Int(e.precision * 100)) % over \(e.loads) loads, calibration error \(e.calibrationError); Platt a \(outcome.a), b \(outcome.b); \(outcome.commits) commits, \(outcome.syntheticRows) synthetic rows, \(Int((predictor.lastTrainingSeconds ?? 0) * 1000)) ms")
            check(e.netTop1 > e.ruleTop1, "the net's holdout top-1 beats the rules' (\(e.netTop1) > \(e.ruleTop1))")
            check(outcome.syntheticRows == 0, "≥ 300 real commits: no synthetic rows mixed in")
            check(!predictor.netRanks, "trained, but no commit scored yet: the gate stays closed, the rules rank")
            // Schema 2: the gate is prequential (each commit scored by the live net when it is logged).
            simulate(60, seed: 11)
            let record = predictor.statsForTesting?.prequential
            note("prequential over 60 new commits: net top-1 \(Int((record?.netTop1 ?? 0) * 100)) %, rules \(Int((record?.ruleTop1 ?? 0) * 100)) % (\(Int(record?.scored ?? 0)) scored)")
            check(predictor.gateOpen && predictor.netRanks, "≥ 30 commits scored and the net's top-1 ≥ the rules': the gate opens, the net ranks")
            check(SearchNet.thetaRange.contains(outcome.theta) && (e.loads < SearchNet.minLoadsForPrecision || e.precision >= 0.7 || outcome.theta == SearchNet.thetaRange.upperBound),
                  "θ within [0.4, 0.9] (\(outcome.theta)), holdout precision ≥ 70 % where it loads (\(e.precision))")
            check(directoryFiles.contains("search.net"), "the weight file is written")
            let saved = TinyNet.load(contentsOf: predictor.filesForTesting.netURL, schemaVersion: SearchNet.schemaVersion, sizes: SearchNet.sizes)
            check(saved?.net == predictor.net && saved?.extras["a"] == outcome.a && saved?.extras["b"] == outcome.b && saved?.extras["theta"] == outcome.theta
                  && saved?.sampleCount == UInt64(samples.rows), "…with Platt's a and b, θ and the sample count in it")

            // The net learned the habits.
            fake.idle = 0
            let a = history("https://news-a.example/", "News A", visits: 50), b = history("https://news-b.example/", "News B", visits: 40)
            fake.now = date(day: 200, hour: 9)
            type("ne", [search("ne", typed: true), a, b])
            let morning = predictor.lastProbabilities
            fake.now = date(day: 200, hour: 20)
            type("ne", [search("ne", typed: true), a, b])
            let evening = predictor.lastProbabilities
            note("\"ne\" morning p = \(morning.map { (($0 * 100).rounded()) / 100 }), evening p = \(evening.map { (($0 * 100).rounded()) / 100 })")
            check(morning.count == 3 && morning[1] > morning[2] && evening[2] > evening[1], "\"ne\": news A ranks first in the morning, news B in the evening")
            func jensen(_ t: String) -> [Suggestion] { [search(t, typed: true), search("jensen huang"), search("jensen hughes")] }
            type("jensen hu", jensen("jensen hu"))
            let p = predictor.lastProbabilities
            check(p.count == 3 && p[1] > p[0] && p[1] > p[2], "\"jensen hu\": the suggestion \"jensen huang\" ranks first (\(p))")
            let entry = fake.entries.last
            fake.fire(entry)
            if predictor.decision?.loadFirst == true {
                check(fake.calls.last.map { $0.urls.first == searchURL("jensen huang") && $0.isSearch && $0.loadFirst } ?? false,
                      "…and its search results page loads hidden")
            }
            SearchPredictor.barClosed(in: model)

            await schedule(samples: samples)
            await gate(samples: samples, good: outcome.net)
        }

        /// Schema 2's cadence since Dec 11: every new commit, no debounce; no idle or 24 h condition (Low Power defers it)
        /// (schema 1: once per 24 h, ≥ 100 new rows, 60 s idle, never in Low Power Mode).
        func schedule(samples: Trainer.Samples) async {
            _ = await until(5) { self.predictor.trainingDecision() != .running }
            outcomes = []
            predictor.trainNowForTesting()   // the commits since the last training
            _ = await until(60) { !self.outcomes.isEmpty }
            check(predictor.trainingDecision() == .notDue, "schedule: just trained → not due (\(predictor.trainingStateForTesting))")
            fake.idle = 0
            fake.lowPower = true
            simulate(1, seed: 98)
            predictor.filesForTesting.drainForTesting()
            check(await until(2) { self.predictor.trainingDecision() == .start }, "schedule: one new commit → due (since Dec 11), busy user or not")
            fake.lowPower = false
            predictor.learning.automatic = true
            let entries = fake.entries.count
            outcomes = []
            predictor.considerTraining()
            check(fake.entries.dropFirst(entries).isEmpty, "…it starts at once: no debounce since Dec 11")
            check(await until(60) { !self.outcomes.isEmpty }, "…then trains")
            check(predictor.lastTrainingSeconds.map { $0 > 0 && $0 < 30 } ?? false,
                  "one training of \(sampleRows) rows took \(Int((predictor.lastTrainingSeconds ?? 0) * 1000)) ms on the I/O queue (debug build)")
            predictor.learning.automatic = false
            setMode(.efficiency)
            check(predictor.trainingDecision() == .off, "Efficiency: never trains")
            setMode(.performance)
            _ = await until(2) { self.predictor.net != nil }
        }

        func gate(samples: Trainer.Samples, good: TinyNet) async {
            // The gate is the prequential record's (closed here: this part checks the rules rank).
            predictor.gateForTesting = false
            var options = Trainer.Options()
            options.learningRate = 0
            let worse = SearchNet.train(samples, current: good, start: TinyNet(sizes: SearchNet.sizes, seed: 99), options: options)
            check(worse.map { !$0.adopted && $0.net == good } ?? false, "never regress: a worse new net is not adopted, the old one stays")
            let fresh = SearchNet.train(samples, current: nil)
            check(fresh?.adopted == true, "no current net: the trained one is adopted")
            check(!SearchPredictorStats.Prequential().gateOpen, "no commit scored: the gate is closed")

            // A user the rules always predict: the net can't beat them.
            var random = TinyNet.Random(seed: 3)
            var values: [Float] = []
            for group in 0..<300 {
                let right = Int(random.next() % 3)
                for row in 0..<3 {
                    for _ in 0..<SearchFeatures.count { values.append(random.nextFloat()) }
                    values += [row == right ? 1 : 0, Float(group), row == right ? 1 : 0, Float(group), 1]
                }
            }
            let perfectRules = Trainer.Samples(values: values, rows: 900, inputWidth: SearchFeatures.count, targetWidth: SearchNet.targetWidth)
            let loses = SearchNet.train(perfectRules, current: nil)
            check(loses.map { $0.evaluation.netTop1 < $0.evaluation.ruleTop1 && $0.commits == 300 } ?? false,
                  "a net worse than the rules on the holdout (net \(loses?.evaluation.netTop1 ?? -1), rules \(loses?.evaluation.ruleTop1 ?? -1))")
            if let loses {
                try? loses.net.write(to: predictor.filesForTesting.netURL, schemaVersion: SearchNet.schemaVersion, sampleCount: 900, extras: loses.extras)
                predictor.reloadNetForTesting()
                _ = await until(2) { self.predictor.net != nil }
                type("gi", [search("gi", typed: true), history("https://github.com/", visits: 5)])
                check(predictor.net != nil && !predictor.netRanks && predictor.lastProbabilities.isEmpty && predictor.decision?.loadFirst == true,
                      "…and the rules rank (the history hit loads)")
                SearchPredictor.barClosed(in: model)
            }

            // Another schema version or shape is ignored.
            try? good.write(to: predictor.filesForTesting.netURL, schemaVersion: 1, sampleCount: 1, extras: ["gate": 1])
            predictor.reloadNetForTesting()
            predictor.filesForTesting.drainForTesting()
            await sleep(0.05)
            check(predictor.net == nil, "a weight file of another schema version (1) is ignored")
            try? TinyNet(sizes: [SearchFeatures.count, 16, 1], seed: 1).write(to: predictor.filesForTesting.netURL, schemaVersion: SearchNet.schemaVersion, sampleCount: 1, extras: ["gate": 1])
            predictor.reloadNetForTesting()
            predictor.filesForTesting.drainForTesting()
            await sleep(0.05)
            check(predictor.net == nil, "…and one of another shape")
        }

        // MARK: A net with known outputs

        /// Logit z = 10 · feature `feature` − 5: by default a function of the visit count only.
        /// Schema 2 reads it listwise: p = e^z / (1 + Σ e^z over the list), Platt a = 1, b = 0.
        func knownNet(feature: Int = 12) -> TinyNet {
            var parameters = [Float](repeating: 0, count: TinyNet.parameterCount(sizes: SearchNet.sizes))
            let second = SearchFeatures.count * 32 + 32, output = second + 32 * 16 + 16
            parameters[feature * 32] = 1 // input → hidden unit 0
            parameters[second] = 1       // hidden 0 → second hidden unit 0
            parameters[output] = 10      // → output
            parameters[output + 16] = -5 // output bias
            return TinyNet(sizes: SearchNet.sizes, parameters: parameters)!
        }

        func crafted() async {
            setMode(.performance)
            fake.idle = 0
            predictor.gateForTesting = true
            try? knownNet().write(to: predictor.filesForTesting.netURL, schemaVersion: SearchNet.schemaVersion, sampleCount: UInt64(sampleRows),
                                  extras: ["a": 1, "b": 0, "theta": 0.6, "trainedAt": Float(Date().timeIntervalSinceReferenceDate / 86_400)])
            predictor.reloadNetForTesting()
            check(await until(2) { self.predictor.net == self.knownNet() } && predictor.netRanks && predictor.theta == 0.6, "a net file with the gate open: the net ranks")
            let a = history("https://a.example/", visits: 999), b = history("https://b.example/", visits: 10)
            let c = history("https://c.example/", visits: 8), d = history("https://d.example/", visits: 20)
            var entry = type("zz", [search("zz", typed: true), a, b, c, d])
            var p = predictor.lastProbabilities
            // Schema 2: listwise, so the list's probabilities share 1 with "none" (schema 1: independent sigmoids).
            check(p.count == 5 && p[1] > 0.98 && p.reduce(0, +) <= 1.0001 && p[4] > p[2] && p[2] > p[3] && p[3] > p[0],
                  "known outputs, listwise: \(p.map { (($0 * 1000).rounded()) / 1000 })")
            check(entry == nil && fake.calls.last?.urls.first?.host == "a.example", "with the net: at once, no pause (since Dec 11)")
            fake.fire(entry)
            check(fake.calls.last.map { $0.urls.first?.host == "a.example" && $0.loads.prefix(3).allSatisfy { $0 } && $0.urls.count == 5 } ?? false,
                  "the net ranks: its first three candidates reach admission")
            check(predictor.decision?.probabilities == [p[1], p[4], p[2], p[3], p[0]], "admission receives probabilities in ranked URL order")
            let e = history("https://e.example/", visits: 60), f = history("https://f.example/", visits: 50)
            SearchPredictor.barClosed(in: model)
            entry = type("zzz", [search("zzz", typed: true), e, f])
            p = predictor.lastProbabilities
            check(p[1] < 0.6 && p[2] < p[1] && p[2] >= 0.15, "a close race (\(p[1]) vs \(p[2])): p₁ < θ…")
            fake.fire(entry)
            check(fake.calls.last.map { $0.loadFirst && $0.urls.first?.host == "e.example" } ?? false, "…the leading guess qualifies for a free slot")
            SearchPredictor.barClosed(in: model)
            entry = type("zzzz", [search("zzzz", typed: true), e, b])
            p = predictor.lastProbabilities
            fake.fire(entry)
            check(p[1] - p[2] >= 0.15 && p[1] < 0.8 && fake.calls.last.map { $0.loadFirst && $0.urls.first?.host == "e.example" } ?? false,
                  "p₁ ≥ θ with a margin ≥ 0.15 loads (\(p[1]) vs \(p[2]))")
            SearchPredictor.barClosed(in: model)
            entry = type("zzzzz", [search("zzzzz", typed: true), history("https://g.example/", visits: 30)])
            p = predictor.lastProbabilities
            fake.fire(entry)
            check(p[1] < 0.6 && fake.calls.last.map { $0.urls.first?.host == "g.example" && $0.loadFirst } ?? false, "p₁ below the old threshold (\(p[1])) can use a free slot")
            SearchPredictor.barClosed(in: model)

            // A net sure of the typed URL (feature 6) still never loads an unvisited one.
            try? knownNet(feature: 6).write(to: predictor.filesForTesting.netURL, schemaVersion: SearchNet.schemaVersion,
                                             sampleCount: UInt64(sampleRows), extras: ["a": 1, "b": 0, "theta": 0.6])
            predictor.reloadNetForTesting()
            _ = await until(2) { self.predictor.net == self.knownNet(feature: 6) }
            entry = type("newsite.com", [typedURL("newsite.com")])
            fake.fire(entry)
            check(predictor.lastProbabilities.first.map { $0 > 0.99 } ?? false && predictor.decision?.loadFirst == false,
                  "the net: a typed-but-unvisited URL never loads early, however sure")
            SearchPredictor.barClosed(in: model)
        }

        // MARK: Forgetting

        func forgetting() async {
            predictor.flushStatsForTesting()
            predictor.filesForTesting.drainForTesting()
            check(directoryFiles.contains("salt") && directoryFiles.contains("search-v2.samples") && directoryFiles.contains("search.stats"),
                  "before forgetting: salt, samples, statistics on disk (\(directoryFiles))")
            let oldSalt = try? Data(contentsOf: predictor.filesForTesting.saltURL)
            await forget()
            check(directoryFiles.isEmpty, "forget: every file is gone")
            check(predictor.net == nil && predictor.statsForTesting == nil && predictor.rowsTotal == nil, "forget: nothing in memory")
            let pick = history("https://fresh.example/", visits: 1)
            session([("fr", [search("fr", typed: true), pick])], commit: pick)
            check(predictor.filesForTesting.samplesForTesting().rows == 2, "a later commit starts clean (2 rows)")
            check(await statsLoaded() && predictor.statsForTesting?.count == 3, "…with fresh statistics (1 candidate, 1 prefix, 1 pair)")
            let newSalt = try? Data(contentsOf: predictor.filesForTesting.saltURL)
            check(newSalt?.count == 8 && newSalt != oldSalt, "…under a new salt")
        }

        func hashedFiles() async {
            let secret = history("https://zebracorn-secret.example/page", "Zebracorn Secret", visits: 7)
            session([("zebracorn", [search("zebracorn", typed: true), secret]), ("zebracorn s", [search("zebracorn s", typed: true), secret])], commit: secret)
            predictor.flushStatsForTesting()
            predictor.filesForTesting.drainForTesting()
            var found: [String] = []
            for name in directoryFiles {
                guard let data = try? Data(contentsOf: Predict.directory.appendingPathComponent(name)) else { continue }
                for needle in ["zebracorn", "Zebracorn", "zebracorn-secret.example"] where data.range(of: Data(needle.utf8)) != nil { found.append(name) }
            }
            check(directoryFiles.contains("search.stats") && found.isEmpty, "the typed text and the URL appear in no file (\(directoryFiles.joined(separator: ", ")))")
        }

        // MARK: Cost

        func timing() async {
            setMode(.performance)
            predictor.gateForTesting = true
            try? knownNet().write(to: predictor.filesForTesting.netURL, schemaVersion: SearchNet.schemaVersion, sampleCount: UInt64(sampleRows),
                                  extras: ["gate": 1, "theta": 0.6, "trainedAt": Float(Date().timeIntervalSinceReferenceDate / 86_400)])
            predictor.reloadNetForTesting()
            _ = await until(2) { self.predictor.netRanks }
            let rows = [search("ab", typed: true)] + (0..<6).map { history("https://site\($0).example/path/\($0)", "Site \($0) page", visits: $0 * 10) }
                + [search("ab one"), search("ab two"), search("ab three")]
            func micro(_ n: Int, _ body: () -> Void) -> String {
                let start = DispatchTime.now().uptimeNanoseconds
                for _ in 0..<n { body() }
                return String(format: "%.1f", Double(DispatchTime.now().uptimeNanoseconds - start) / Double(n) / 1_000)
            }
            func note(_ label: String, _ value: String) { print("  time \(label): \(value) µs (debug build)"); fflush(stdout) }

            // Features and Net A's scores alone (the statistics loaded, 10 candidates).
            let typed = SearchFeatures.Typed("ab")
            let candidates = SearchFeatures.candidates(from: rows, typed: typed)
            let now = Date(), time = SearchTime(now), stats = predictor.statsForTesting
            let net = knownNet(), workspace = TinyNet.Workspace(for: net)
            note("features + scoring, 10 candidates", micro(5_000) {
                for candidate in candidates {
                    SearchFeatures.fill(workspace.input.baseAddress!, candidate, typed: typed, time: time, now: now, tabHost: "site1.example",
                                        stats: stats, prefixTotal: 1)
                    net.predict(workspace)
                }
            })
            // The whole hook: rows to candidates, features, rules, the net, the decision.
            var i = 0
            note("per keystroke, the whole hook, with the net", micro(2_000) {
                i += 1
                SearchPredictor.barChanged(rows, typed: i & 1 == 0 ? "ab" : "abc", in: model)
            })
            check(predictor.netRanks && predictor.lastProbabilities.count == 10, "…measured with the net ranking 10 candidates")
            // A net that has not earned its place (gate closed): the rules rank. Left in place for
            // the end-to-end part, which then runs on the rules too.
            predictor.gateForTesting = false
            try? knownNet().write(to: predictor.filesForTesting.netURL, schemaVersion: SearchNet.schemaVersion, sampleCount: UInt64(sampleRows),
                                  extras: ["gate": 0, "theta": 0.6, "trainedAt": Float(Date().timeIntervalSinceReferenceDate / 86_400)])
            predictor.reloadNetForTesting()
            _ = await until(2) { self.predictor.net != nil }
            check(predictor.net != nil && !predictor.netRanks, "…and with a net whose gate is closed, the rules rank")
            note("per keystroke, the whole hook, rules (before the net has earned its place)", micro(2_000) {
                i += 1
                SearchPredictor.barChanged(rows, typed: i & 1 == 0 ? "ab" : "abc", in: model)
            })
            SearchPredictor.barClosed(in: model)
            fake.entries.removeAll()
        }

        // MARK: End to end

        func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

        func endToEnd() async {
            server = try? SelfTestHTTPServer(route: { @Sendable path in
                var response = SelfTestHTTPServer.Response()
                response.body = Data("<!doctype html><title>\(path)</title><h1>\(path)</h1>".utf8)
                return response
            })
            guard let server else { check(false, "test server"); return }
            port = await server.start()
            defer { server.stop() }
            setMode(.performance)
            var live = SearchPredictor.Environment.live
            let typingEnded = live.typingEnded
            live.typingEnded = { [unowned self] model in self.ended += 1; typingEnded(model) }
            // Only #1 reaches the Preloader: #2 and #3 would open connections (the search
            // engine's among them), and the test stays on 127.0.0.1. Preconnects: pauses().
            let preloadPages = live.preloadPages
            live.preloadPages = { urls, model, loads, searches in preloadPages(Array(urls.prefix(1)), model, Array(loads.prefix(1)), Array(searches.prefix(1))) }
            predictor.environment = live
            predictor.timings.pagePause = [.performance: 0.05]
            Preloader.shared.timings.pageGrace = 0.3
            for path in ["/", "/page", "/arc-page", "/arc-two"] { for _ in 0..<3 { HistoryStore.shared.recordVisit(url: url(path), title: "Page") } }

            Preferences.shared.interface = .brave
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            model.newTab(url: nil)
            await sleep(0.3)
            guard let omnibox = (controller.chrome as? BraveChrome)?.toolbar.omnibox else { check(false, "Horizontal layout's omnibox"); return }
            let prefix = "127.0.0.1:\(port)/pa"
            func typeOmnibox(_ text: String) {
                omnibox.focus()
                guard let editor = omnibox.field.currentEditor() as? NSTextView else { return }
                editor.string = text
                editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
                omnibox.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: omnibox.field))
            }
            func hidden(_ path: String, hits: Int) async -> WKWebView? {
                let loaded = await until(5) {
                    guard let page = Preloader.shared.page, page.url == self.url(path), let view = page.host.webView else { return false }
                    return !view.isLoading && view.url != nil && server.hits(path) == hits
                }
                return loaded ? Preloader.shared.page?.host.webView : nil
            }

            /// Rule 12: nothing of a test is on any display.
            func offScreen(_ what: String) {
                let shown = NSApp.windows.filter { window in window.isVisible && NSScreen.screens.contains { $0.frame.intersects(window.frame) } }
                check(shown.isEmpty, "\(what): no window on any display (\(shown.map { "\(Swift.type(of: $0)) \($0.frame)" }))")
            }

            // Horizontal: a right guess.
            var before = Predict.stats
            typeOmnibox(prefix)
            var view = await hidden("/page", hits: 1)
            check(view != nil, "Horizontal: typing \"\(prefix)\" loads the visited page hidden, one request")
            check(omnibox.inlineTarget == url("/page"), "…the omnibox completes it inline")
            var tab = model.selectedTab
            omnibox.activateDefault()
            check(view != nil && tab?.webView === view && server.hits("/page") == 1, "Return: the tab shows the hidden page, no second request")
            check(Predict.stats["pagesPreloaded"] == (before["pagesPreloaded"] ?? 0) + 1 && Predict.stats["pagesUsed"] == (before["pagesUsed"] ?? 0) + 1,
                  "Predict.stats: pagesPreloaded and pagesUsed went up")

            // Horizontal: a whole host typed (Return opens "http://host", history has "http://host/").
            model.newTab(url: nil)
            await sleep(0.1)
            let hostTab = model.selectedTab
            typeOmnibox("127.0.0.1:\(port)")
            check(await until(5) { Preloader.shared.page?.host.webView?.isLoading == false && server.hits("/") == 1 }, "a whole visited host typed: its page loads hidden")
            let hostView = Preloader.shared.page?.host.webView
            offScreen("the omnibox and its dropdown")
            omnibox.activateDefault()
            check(hostView != nil && hostTab?.webView === hostView && server.hits("/") == 1, "…and Return adopts it")

            // Horizontal: a wrong guess (⌫ drops the completion, Return opens the typed URL). The
            // typed URL is on the guess's site, which Preloader.hostToAdopt would take on: off here.
            Preloader.shared.adoptsSameSite = false
            model.newTab(url: nil)
            await sleep(0.1)
            before = Predict.stats
            let endedBefore = ended
            typeOmnibox(prefix)
            view = await hidden("/page", hits: 2)
            tab = model.selectedTab
            if let editor = omnibox.field.currentEditor() as? NSTextView {
                _ = omnibox.control(omnibox.field, textView: editor, doCommandBy: #selector(NSResponder.deleteBackward(_:)))
            }
            omnibox.activateDefault()
            check(view != nil && tab?.webView !== view && ended > endedBefore, "a wrong guess: the tab loads what was opened, not the hidden page")
            check(await until(3) { Preloader.shared.page == nil } && Preloader.shared.lastDrop == .unused && server.hits("/page") == 2,
                  "…the hidden page is dropped after the grace (\(Preloader.shared.lastDrop.map(\.rawValue) ?? "-"))")
            check(Predict.stats["pagesUsed"] == before["pagesUsed"], "…pagesUsed unchanged")
            Preloader.shared.adoptsSameSite = true

            // Horizontal: Esc.
            model.newTab(url: nil)
            await sleep(0.1)
            let endedEsc = ended
            typeOmnibox(prefix)
            view = await hidden("/page", hits: 3)
            if let editor = omnibox.field.currentEditor() as? NSTextView {
                _ = omnibox.control(omnibox.field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
            }
            check(view != nil && ended == endedEsc + 1, "Esc: typingEnded")
            check(await until(3) { Preloader.shared.page == nil } && Preloader.shared.lastDrop == .unused, "…the hidden page goes after the grace")

            // Vertical: the command bar.
            Preferences.shared.interface = .arc
            await sleep(0.3)
            check(controller.chrome is ArcChrome, "Vertical layout installed")
            let arcPrefix = "127.0.0.1:\(port)/arc-p"
            before = Predict.stats
            controller.showCommandBar(.newTab)
            controller.commandBarView?.testType(arcPrefix)
            view = await hidden("/arc-page", hits: 1)
            check(view != nil, "Vertical: typing \"\(arcPrefix)\" in the command bar loads the visited page hidden")
            check(controller.commandBarView?.suggestions.first?.url == url("/arc-page"), "…the command bar completes it")
            offScreen("the command bar")
            controller.commandBarView?.testCommit()
            check(view != nil && model.selectedTab?.webView === view && server.hits("/arc-page") == 1, "Return: the new tab shows the hidden page, no second request")
            check(Predict.stats["pagesPreloaded"] == (before["pagesPreloaded"] ?? 0) + 1 && Predict.stats["pagesUsed"] == (before["pagesUsed"] ?? 0) + 1,
                  "Predict.stats: pagesPreloaded and pagesUsed went up")

            before = Predict.stats
            controller.showCommandBar(.newTab)
            // /arc-page is open in the selected tab now: the bar offers no history row for it.
            let otherPrefix = "127.0.0.1:\(port)/arc-t"
            controller.commandBarView?.testType(otherPrefix + "w")
            view = await hidden("/arc-two", hits: 1)
            controller.commandBarView?.testType(otherPrefix)   // a deletion: no completion, Return opens what is typed
            controller.commandBarView?.testCommit()
            check(view != nil && model.selectedTab?.webView !== view, "Vertical, a wrong guess: no adoption")
            check(await until(3) { Preloader.shared.page == nil } && Preloader.shared.lastDrop == .unused && server.hits("/arc-two") == 1
                  && Predict.stats["pagesUsed"] == before["pagesUsed"],
                  "…the hidden page is dropped after the grace (\(Preloader.shared.lastDrop.map(\.rawValue) ?? "-"), \(server.hits("/arc-two")) request)")

            controller.showCommandBar(.newTab)
            controller.commandBarView?.testType(otherPrefix + "w")
            view = await hidden("/arc-two", hits: 2)
            let endedDismiss = ended
            controller.dismissCommandBar()
            check(view != nil && ended == endedDismiss + 1, "the command bar is dismissed: typingEnded")
        }
    }
}
#endif
