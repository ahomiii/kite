#if DEBUG
import AppKit

/// Self-test of Net A's schema 2 (docs/predict-nets/net-a-search.md): listwise scores and
/// their calibration, the prequential record and gate, the new features (rules' pick, pick
/// recency, streak, site prior), logging every typed text with weights and abandoned bars,
/// `SearchPredictor.probability(for:)`, the migration of schema 1 samples, the pretraining from
/// history, and a bench of schema 1's way against schema 2's on a simulated user (top-1 by typed
/// length, calibration, hidden loads and time saved, commits until the net beats the rules).
///
/// Run invisibly (debug app bundle, own data dir):
///   Kite -KiteBackground YES -KiteDataDir <dir> -KiteSearchNetSelfTest YES
/// Prints "  ok   …" / "  FAIL …" lines, "  ..   …" notes and
/// "SEARCH NET SELFTEST: n passed, m failed"; exits 0 only when nothing failed. No page is
/// loaded: the Preloader is never called (an injected environment), nothing touches the network.
@MainActor
enum SearchNetSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteSearchNetSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        let defaults = UserDefaults.standard
        let keys = [PerformanceMode.defaultsKey, "searchSuggestions"] + Predict.Counter.allCases.map(\.key)
        let saved = keys.map { defaults.object(forKey: $0) }
        let runner = Runner()
        let finish = { (reason: String?) in
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
            if let reason { runner.check(false, reason) }
            print("SEARCH NET SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 290) { MainActor.assumeIsolated { finish("timed out") } }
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

    @MainActor private final class Runner {
        static var signalSource: DispatchSourceSignal?
        var passed = 0, failed = 0
        let fake = SearchPredictSelfTest.Fake()
        var predictor: SearchPredictor { SearchPredictor.shared }
        let model = BrowserModel(isPrivate: false)
        var outcomes: [SearchNet.Outcome?] = []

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
        func near(_ a: Float, _ b: Float, _ tolerance: Float = 1e-4) -> Bool { abs(a - b) <= tolerance }
        func percent(_ x: Float) -> String { "\(Int((x * 100).rounded())) %" }
        func ms(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 }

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
        func date(day: Int, hour: Int, minute: Int = 0) -> Date {
            var parts = DateComponents()
            parts.year = 2026
            parts.month = 11
            parts.day = 2
            parts.hour = hour
            parts.minute = minute
            return Calendar.current.date(byAdding: .day, value: day, to: Calendar.current.date(from: parts)!)!
        }
        func session(_ steps: [(String, [Suggestion])], commit: Suggestion?) {
            for (typed, rows) in steps { SearchPredictor.barChanged(rows, typed: typed, in: model) }
            if let commit { SearchPredictor.barCommitted(commit, in: model) } else { SearchPredictor.barClosed(in: model) }
        }
        var files: SearchPredictorFiles { predictor.filesForTesting }
        var directoryFiles: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: Predict.directory.path)) ?? []).sorted() }
        func forget() async {
            Predict.forget()
            files.drainForTesting()
            await sleep(0.02)
        }
        func statsLoaded() async -> Bool { await until(3) { self.predictor.statsForTesting != nil } }

        /// Logit z = 10 · feature `feature` − 5 (the visit count by default).
        func knownNet(feature: Int = 12) -> TinyNet {
            var parameters = [Float](repeating: 0, count: TinyNet.parameterCount(sizes: SearchNet.sizes))
            let second = SearchFeatures.count * 32 + 32, output = second + 32 * 16 + 16
            parameters[feature * 32] = 1
            parameters[second] = 1
            parameters[output] = 10
            parameters[output + 16] = -5
            return TinyNet(sizes: SearchNet.sizes, parameters: parameters)!
        }

        // MARK: Run

        func run() async {
            await sleep(0.3)
            Preferences.shared.searchSuggestions = false
            Preferences.shared.performanceMode = .performance
            guard Predict.allowed else {
                check(false, "Predict.allowed in Performance (Low Power Mode, heat or a metered network stop it)")
                return
            }
            predictor.environment = fake.environment
            predictor.learning.automatic = false
            predictor.onTrained = { [unowned self] in self.outcomes.append($0) }
            SearchPredictor.historySites = { $0([]) }
            fake.now = date(day: 0, hour: 12)
            await forget()

            math()
            prequential()
            await features()
            await logging()
            await probabilityAPI()
            await migration()
            await pretraining()
            await bench()
            SearchPredictor.sitePrior = nil
            await forget()
        }

        // MARK: Scores, weights, decision

        func math() {
            var z: [Float] = [0, Float(log(2.0))]
            z.withUnsafeMutableBufferPointer { SearchNet.listwise($0.baseAddress!, count: 2) }
            check(near(z[0], 0.25) && near(z[1], 0.5), "listwise: e^z / (1 + Σ e^z): [0, ln 2] → [0.25, 0.5], 0.25 left for \"none\"")
            var big: [Float] = [80, 79]
            big.withUnsafeMutableBufferPointer { SearchNet.listwise($0.baseAddress!, count: 2) }
            check(big.allSatisfy(\.isFinite) && near(big[0] + big[1], 1, 1e-3), "…stable for large logits")
            check(near(SearchNet.calibrated(0.3, a: 1, b: 0), 0.3) && near(SearchNet.logit(0.5), 0)
                  && SearchNet.calibrated(0.3, a: 1, b: 1) > 0.3 && SearchNet.calibrated(0.3, a: 0.5, b: 0) > 0.3,
                  "calibration σ(a · logit p + b): identity at (1, 0), monotone")
            let w = SearchNet.weights(typedLengths: [1, 2, 3, 5, 10])
            check(near(w.reduce(0, +), 3) && zip(w, w.dropFirst()).allSatisfy { $0 > $1 } && near(w[0] / w[2], 1 / 0.6667, 1e-3),
                  "snapshot weights: 1 / (1 + 0.25 (length − 1)), a session weighs 3: \(w.map { (($0 * 100).rounded()) / 100 })")
            check(SearchNet.weights(typedLengths: [4]) == [1] && near(SearchNet.weights(typedLengths: [2, 3], factor: 0.5).reduce(0, +), 1),
                  "…one snapshot weighs 1; an abandoned session half")
            check(SearchNet.loadsFirst(p1: 0.6, p2: 0.39, theta: 0.6) && SearchNet.loadsFirst(p1: 0.6, p2: 0.55, theta: 0.6)
                  && !SearchNet.loadsFirst(p1: 0.5999, p2: 0, theta: 0.6),
                  "load #1 when its calibrated p ≥ θ, whatever p₂ (schema 1 also asked for a margin)")
            var row = [Float](repeating: 0, count: SearchFeatures.count)
            row[0] = 2.0 / 20; row[8] = 1
            let short = row.withUnsafeBufferPointer { SearchNet.mayLoad($0.baseAddress!) }
            row[0] = 3.0 / 20
            let long = row.withUnsafeBufferPointer { SearchNet.mayLoad($0.baseAddress!) }
            row[8] = 0; row[10] = 1
            let tab = row.withUnsafeBufferPointer { SearchNet.mayLoad($0.baseAddress!) }
            check(!short && long && !tab, "may load as #1: a search from 3 characters, never an open tab")
            check(SearchNet.sizes == [29, 32, 16, 1] && TinyNet.parameterCount(sizes: SearchNet.sizes) == 1_505 && SearchNet.width == 34,
                  "shape 29 → 32 → 16 → 1 (1,505 parameters), rows of 34")
        }

        // MARK: Prequential record

        func snapshot(net: Int, rule: Int?, label: Int?, p: Float = 0.9, weight: Float = 1, mayLoad: Bool = true) -> SearchPredictorStats.Prequential.Snapshot {
            var raw: [Float] = [0.05, 0.05, 0.05]
            raw[net] = p
            return .init(raw: raw, calibrated: raw, label: label, ruleTop: rule, weight: weight, topMayLoad: mayLoad)
        }

        func prequential() {
            typealias Record = SearchPredictorStats.Prequential
            var record = Record()
            check(!record.gateOpen, "prequential: nothing scored, the gate is closed")
            var tie = Record()
            tie.record([snapshot(net: 0, rule: 0, label: 0)], abandoned: false)
            check(!tie.gateOpen, "a commit where net and rules were both right: closed (a tie is not better)")
            record.record([snapshot(net: 0, rule: 1, label: 0)], abandoned: false)
            check(record.gateOpen && record.scored == 1, "the first commit where the net beat the rules: open (no minimum count)")
            for _ in 0..<29 { record.record([snapshot(net: 0, rule: 1, label: 0)], abandoned: false) }
            check(record.gateOpen && near(record.netTop1, 1) && near(record.ruleTop1, 0), "30 such commits: open (net 100 %, rules 0 %)")
            for _ in 0..<5 { record.record([snapshot(net: 0, rule: 1, label: nil)], abandoned: true) }
            check(record.scored == 30 && record.gateOpen, "abandoned sessions don't count for top-1")
            var commits = 0
            while record.gateOpen, commits < 200 { record.record([snapshot(net: 0, rule: 1, label: 1)], abandoned: false); commits += 1 }
            check(!record.gateOpen && commits > 10 && commits < 60,
                  "the rules right and the net wrong from now on: the gate closes after \(commits) commits (decay 0.98 per commit)")
            var mixed = Record()
            mixed.record([snapshot(net: 0, rule: 0, label: 0, weight: 3), snapshot(net: 0, rule: 1, label: 1, weight: 1)], abandoned: false)
            check(near(mixed.netTop1, 0.75) && near(mixed.ruleTop1, 1), "a commit's snapshots count by their weights (net 3/4, rules 4/4)")

            // θ from the would-be loads, Platt's data from the score bins.
            var loads = Record()
            var snapshots: [Record.Snapshot] = []
            for i in 0..<10 { snapshots.append(snapshot(net: 0, rule: nil, label: i < 2 ? 0 : 1, p: 0.45)) }
            for i in 0..<20 { snapshots.append(snapshot(net: 0, rule: nil, label: i < 18 ? 0 : 1, p: 0.85)) }
            loads.record(snapshots, abandoned: false)
            check(loads.theta() == 0.5, "θ: the lowest step whose loads were ≥ 70 % right (0.45: 20 %, 0.85: 90 % → 0.5; got \(loads.theta() ?? -1))")
            var band = Record()
            band.record((0..<10).map { i in snapshot(net: 0, rule: nil, label: i < 4 ? 0 : 1, p: 0.45) }
                        + (0..<40).map { _ in snapshot(net: 0, rule: nil, label: 0, p: 0.95) }, abandoned: false)
            check(band.theta() == 0.5, "θ: a band right only 40 % of the time is left out, though the total above 0.4 is 88 % right")
            check(Record().theta() == nil, "θ: nothing to say with too few loads")
            var wrong = Record()
            wrong.record((0..<20).map { _ in snapshot(net: 0, rule: nil, label: 1, p: 0.95) }, abandoned: false)
            check(wrong.theta() == SearchNet.thetaRange.upperBound, "θ: enough loads, never right enough → the top of the range")
            var skipped = Record()
            skipped.record((0..<20).map { _ in snapshot(net: 0, rule: nil, label: 0, mayLoad: false) }, abandoned: false)
            check(skipped.theta() == nil, "θ: top picks that never load (open tabs, typed URLs) are not loads")
            let platt = loads.plattSamples()
            check(platt.scores.count == 90 && platt.labels.filter { $0 }.count == 30 && platt.scores.allSatisfy(\.isFinite),
                  "Platt's pseudo-samples: each candidate once (\(platt.scores.count)), the opened ones true (\(platt.labels.filter { $0 }.count))")
            let ab = Trainer.platt(scores: platt.scores, labels: platt.labels)
            check(ab.a.isFinite && ab.b.isFinite, "…fit: a \(ab.a), b \(ab.b)")

            // The file keeps it; a schema 1 file reads with an empty record.
            var stats = SearchPredictorStats(salt: 5)
            stats.recordPick("u:https://a.example", prefixes: ["a"], time: SearchTime(fake.now))
            stats.prequential = record
            let data = stats.encoded()
            let decoded = SearchPredictorStats.decode(data, salt: 5)
            check(decoded?.prequential == record && decoded?.count == stats.count, "statistics file: the prequential record round-trips")
            var v1 = Data()
            func put(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { v1.append(contentsOf: $0) } }
            put(SearchPredictorStats.magic); put(1); put(0)
            put(v1.withUnsafeBytes { TinyNet.checksum($0) })
            let old = SearchPredictorStats.decode(v1, salt: 5)
            check(old != nil && old?.prequential == Record(), "a schema 1 statistics file still reads (empty record)")
            var abandon = Record()
            var logged = 0
            for _ in 0..<20 where abandon.mayLogAbandoned { abandon.noteLogged(abandoned: true); logged += 1 }
            for _ in 0..<10 { abandon.noteLogged(abandoned: false) }
            check(logged == 5 && abandon.mayLogAbandoned, "abandoned sessions: at most 5 + one per two commits (\(logged) before any commit)")
        }

        // MARK: Features 24–28

        /// The last logged session's rows: per snapshot, its candidates' features.
        func lastLogged(_ before: Int) -> [[Float]] {
            let samples = files.samplesForTesting()
            return (before..<samples.rows).map { Array(samples.values[($0 * SearchNet.width)..<($0 * SearchNet.width + SearchNet.width)]) }
        }

        func features() async {
            await forget()
            SearchPredictor.sitePrior = { host in host == "prior.example" ? 0.7 : (host == "bad.example" ? .nan : nil) }
            let prior = history("https://prior.example/", "Prior", visits: 5), other = history("https://pro.example/", "Pro", visits: 1)
            let bad = history("https://bad.example/", visits: 1)
            func rows(_ t: String) -> [Suggestion] { [search(t, typed: true), prior, other, bad] }
            SearchPredictor.barChanged(rows("p"), typed: "p", in: model)
            _ = await statsLoaded()
            var keys: [[String]] = []
            predictor.onLoggedForTesting = { k, _ in keys = k }
            session([("p", rows("p")), ("pr", rows("pr")), ("pri", rows("pri")), ("prio", rows("prio"))], commit: prior)
            let f = lastLogged(0)
            check(keys.count == 4 && f.count == 16, "4 snapshots of 4 candidates logged")
            let p = 1, q = 2, b = 3   // prior.example, pro.example, bad.example in each snapshot
            check(f[0 * 4 + p][24] == 0 && f[1 * 4 + p][24] == 1 && f[1 * 4 + q][24] == 0 && f[1 * 4 + 0][24] == 0,
                  "feature 24: the rules' pick (from 2 characters, ≥ 3 visits) is 1, the others 0")
            check(f[1 * 4 + p][26] == 0 && f[2 * 4 + p][26] == 0.25 && f[3 * 4 + p][26] == 0.5 && f[3 * 4 + q][26] == 0,
                  "feature 26: the rules' top-1 for the texts before, back to back (\"pr\", \"pri\" → 2/4 at \"prio\")")
            check(f[0][26] == 0 && f[4][26] == 0, "…the typed row is a new candidate at every text (\"s:p\" ≠ \"s:pr\")")
            check(f[3 * 4 + p][27] == 0.7 && f[3 * 4 + p][28] == 1 && f[3 * 4 + q][27] == 0 && f[3 * 4 + q][28] == 0
                  && f[3 * 4 + 0][28] == 0 && f[3 * 4 + b][27] == 0 && f[3 * 4 + b][28] == 1,
                  "features 27, 28: the site prior and its flag (none: 0, 0; a search: 0, 0; a non-finite prior reads 0)")
            check(f.allSatisfy { $0[25] == 0 }, "feature 25: never picked before → 0")
            fake.now += 3_600
            let before = files.samplesForTesting().rows
            session([("pr", rows("pr"))], commit: other)
            let g = lastLogged(before)
            let expected = SearchFeatures.pickRecency(days: 1.0 / 24)
            check(abs(g[p][25] - expected) < 0.01 && abs(expected - 0.651) < 0.005 && g[q][25] == 0,
                  "feature 25: picked an hour ago → 1 − log1p(60) / log1p(90 days in minutes) = \(g[p][25]); never → 0")
            check(SearchFeatures.pickRecency(days: 0) == 1 && near(SearchFeatures.pickRecency(days: 90), 0) && SearchFeatures.pickRecency(days: 900) == 0,
                  "…1 just now, 0 at 90 days and after")
            check(g.allSatisfy { row in row[0..<SearchFeatures.count].enumerated().allSatisfy { i, v in (i == 19 || i == 20) ? abs(v) <= 1 : (v >= 0 && v <= 1) } },
                  "every feature in [0, 1] (19, 20 in [−1, 1])")
            predictor.onLoggedForTesting = nil
            SearchPredictor.sitePrior = nil
        }

        // MARK: Logging

        func logging() async {
            await forget()
            SearchPredictor.barChanged([search("x", typed: true)], typed: "x", in: model)
            SearchPredictor.barClosed(in: model)
            _ = await statsLoaded()
            let text = "abcdefghijklmno"
            let target = history("https://abc.example/", visits: 9)
            session((1...text.count).map { n in let t = String(text.prefix(n)); return (t, [search(t, typed: true), target]) }, commit: target)
            let samples = files.samplesForTesting()
            let groups = SearchNet.snapshots(in: samples, rows: 0..<samples.rows)
            let lengths = groups.map { Int((samples.values[$0.lowerBound * SearchNet.width] * 20).rounded()) }
            check(lengths == [1, 2, 3, 4] + Array(8...15), "15 typed texts: 12 snapshots, the first 4 and the latest 8 (\(lengths))")
            let weights = groups.map { samples.values[$0.lowerBound * SearchNet.width + SearchNet.Column.weight] }
            check(near(weights.reduce(0, +), 3, 1e-3) && zip(weights, weights.dropFirst()).allSatisfy { $0 > $1 }
                  && groups.allSatisfy { g in g.allSatisfy { samples.values[$0 * SearchNet.width + SearchNet.Column.weight] == weights[groups.firstIndex(of: g)!] } },
                  "every row carries its snapshot's weight; shorter texts weigh more; the session weighs 3")
            let record = predictor.statsForTesting?.prequential
            check(record?.commitsLogged == 1 && record?.scored == 0, "the commit is counted as logged; no net, so nothing is scored")

            // Abandoned bars: half weight, capped.
            var abandoned = 0
            for i in 0..<9 {
                let before = files.samplesForTesting().rows
                session([("q", [search("q", typed: true)]), ("q\(i)", [search("q\(i)", typed: true)])], commit: nil)
                if files.samplesForTesting().rows > before { abandoned += 1 }
            }
            check(abandoned == 6, "abandoned bars logged while under 5 + one per two commits: \(abandoned) of 9 after 1 commit")
            let all = files.samplesForTesting()
            let last = SearchNet.snapshots(in: all, rows: 0..<all.rows).suffix(2)
            let w = last.map { all.values[$0.lowerBound * SearchNet.width + SearchNet.Column.weight] }
            check(near(w.reduce(0, +), 1) && last.allSatisfy { g in g.allSatisfy { all.values[$0 * SearchNet.width + SearchNet.Column.label] == 0 } },
                  "an abandoned session: nothing labelled, weighs half of a commit's 2 snapshots (\(w))")
            check(SearchNet.commits(in: all) == 1, "abandoned sessions are not commits")
        }

        // MARK: probability(for:)

        func probabilityAPI() async {
            try? knownNet().write(to: files.netURL, schemaVersion: SearchNet.schemaVersion, sampleCount: 0, extras: ["a": 1, "b": 0, "theta": 0.6])
            predictor.reloadNetForTesting()
            check(await until(2) { self.predictor.net == self.knownNet() }, "a known net is loaded")
            predictor.gateForTesting = false
            let a = history("https://a.example/", visits: 999), b = history("https://b.example/", visits: 10)
            SearchPredictor.barChanged([search("zz", typed: true), a, b], typed: "zz", in: model)
            let pa = SearchPredictor.probability(for: URL(string: "https://a.example/")!)
            let pb = SearchPredictor.probability(for: URL(string: "https://b.example")!)
            let ps = SearchPredictor.probability(for: searchURL("zz"))
            // z: a 5, b 10·log(11)/log(1001) − 5, the search −5.
            let zb = 10 * Float(log(11.0) / log(1001.0)) - 5
            let sum = 1 + exp(Float(5)) + exp(zb) + exp(Float(-5))
            check(pa.map { near($0, exp(5) / sum, 1e-3) } ?? false && pb.map { near($0, exp(zb) / sum, 1e-3) } ?? false && ps.map { $0 < 0.001 } ?? false,
                  "probability(for:): the live net's calibrated p of each candidate (a \(pa ?? -1), b \(pb ?? -1)), also while the rules rank")
            check(!predictor.netRanks && predictor.lastProbabilities.isEmpty, "…without the net ranking (the gate closed)")
            check(SearchPredictor.probability(for: URL(string: "https://elsewhere.example/")!) == nil, "a URL that is no candidate: nil")
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<10_000 { _ = SearchPredictor.probability(for: URL(string: "https://a.example/")!) }
            note("probability(for:) after the first: \(String(format: "%.2f", ms(start) / 10)) µs per call (debug build, cached scores)")
            predictor.gateForTesting = true
            SearchPredictor.barChanged([search("zzz", typed: true), a, b], typed: "zzz", in: model)
            let ranked = predictor.lastProbabilities
            check(ranked.count == 3 && SearchPredictor.probability(for: URL(string: "https://a.example/")!) == ranked[1],
                  "…the same numbers the net ranks with")
            SearchPredictor.barClosed(in: model)
            check(SearchPredictor.probability(for: URL(string: "https://a.example/")!) == nil, "the bar closed: nil")
            predictor.gateForTesting = nil
            predictor.reloadNetForTesting()
        }

        // MARK: Migration

        func migration() async {
            await forget()
            let old = SampleStore(url: files.v1SamplesURL, width: SearchNet.V1.width, capacity: SearchNet.V1.capacity)
            func v1(length: Int, kind: Int, visits: Float = 0, prefix: Bool = false, label: Bool, ruleTop: Bool, group: Float, commit: Float) -> [Float] {
                var row = [Float](repeating: 0, count: SearchNet.V1.width)
                for i in 0..<24 { row[i] = Float(i % 5) / 10 }
                row[0] = Float(length) / 20
                for k in 6...10 { row[k] = k == kind ? 1 : 0 }
                row[2] = prefix ? 1 : 0; row[3] = prefix ? 1 : 0
                row[12] = visits
                row[SearchNet.V1.label] = label ? 1 : 0
                row[SearchNet.V1.ruleTop] = ruleTop ? 1 : 0
                row[SearchNet.V1.group] = group
                row[SearchNet.V1.commit] = commit
                return row
            }
            let many = Float(log(5.0) / log(1001.0))   // 4 visits
            var rows: [Float] = []
            // Commit 100: "gi" (history pick) and "git" (no pick: search from 3 characters).
            rows += v1(length: 2, kind: 9, visits: many, prefix: true, label: true, ruleTop: true, group: 100, commit: 100)
            rows += v1(length: 2, kind: 7, label: false, ruleTop: false, group: 100, commit: 100)
            rows += v1(length: 3, kind: 7, label: false, ruleTop: true, group: 102, commit: 100)
            rows += v1(length: 3, kind: 9, visits: many, prefix: false, label: true, ruleTop: false, group: 102, commit: 100)
            // Commit 104: one character, the bar's first row (no pick).
            rows += v1(length: 1, kind: 7, label: true, ruleTop: true, group: 104, commit: 104)
            old.append(rows: rows)
            check(old.count == 5, "a schema 1 sample file of 2 commits (5 rows)")
            let samples = files.samplesForTesting()
            check(samples.rows == 5 && !FileManager.default.fileExists(atPath: files.v1SamplesURL.path),
                  "migrated into the schema 2 store on first use, the old file deleted (\(samples.rows) rows)")
            func value(_ row: Int, _ column: Int) -> Float { samples.values[row * SearchNet.width + column] }
            check((0..<5).allSatisfy { r in (0..<24).allSatisfy { value(r, $0) == rows[r * SearchNet.V1.width + $0] } },
                  "features 0–23 as they were")
            check((0..<5).map { value($0, 24) } == [1, 0, 1, 0, 0],
                  "feature 24 from the rule top-1 and what the rules read (history pick ≥ 2 characters; search ≥ 3)")
            check((0..<5).allSatisfy { r in (25...28).allSatisfy { value(r, $0) == 0 } }, "features 25–28 neutral (0)")
            check((0..<5).map { value($0, SearchNet.Column.group) } == [0, 0, 2, 2, 4] && (0..<5).map { value($0, SearchNet.Column.commit) } == [0, 0, 0, 0, 4],
                  "groups and commits renumbered from the new store's rows")
            let w = (0..<5).map { value($0, SearchNet.Column.weight) }
            check(near(w[0] + w[2], 2, 1e-4) && w[0] > w[2] && w[0] == w[1] && w[4] == 1, "weights as for new samples (\(w))")
            check((0..<5).map { value($0, SearchNet.Column.label) } == [1, 0, 0, 1, 1] && SearchNet.commits(in: samples) == 2, "labels kept, 2 commits")
            SearchPredictor.barChanged([search("mi", typed: true)], typed: "mi", in: model)
            SearchPredictor.barCommitted(search("mi", typed: true), in: model)
            let after = files.samplesForTesting()
            check(after.rows == 6 && after.values[5 * SearchNet.width + SearchNet.Column.group] == 5, "new commits follow (ids continue)")
            let trained = SearchNet.train(after, current: nil)
            check(trained != nil, "the migrated rows train")
        }

        // MARK: Pretraining

        static let sites: [(host: String, visits: Int)] = [
            ("google.com", 60), ("github.com", 40), ("gmail.com", 30), ("gitlab.com", 6), ("youtube.com", 50), ("yahoo.com", 4),
            ("reddit.com", 30), ("news-a.example", 25), ("news-b.example", 20), ("netflix.com", 12), ("wikipedia.org", 20),
            ("weather.com", 5), ("amazon.com", 15), ("apple.com", 10), ("stackoverflow.com", 25), ("slack.com", 9),
        ]
        var pretrainSites: [SearchPretrain.Site] {
            Self.sites.map { SearchPretrain.Site(host: "www." + $0.host, visits: $0.visits, lastVisit: fake.now) }
                + [SearchPretrain.Site(host: "zebracorn-secret.example", visits: 3, lastVisit: fake.now)]
        }

        func pretraining() async {
            await forget()
            var start = DispatchTime.now().uptimeNanoseconds
            let synthetic = SearchPretrain.samples(sites: pretrainSites, now: fake.now, weight: 0.3)
            let generated = ms(start)
            let groups = SearchNet.snapshots(in: synthetic, rows: 0..<synthetic.rows)
            func value(_ row: Int, _ column: Int) -> Float { synthetic.values[row * SearchNet.width + column] }
            check(synthetic.rows > 1_000 && (0..<synthetic.rows).allSatisfy { value($0, SearchNet.Column.group) < 0 && value($0, SearchNet.Column.commit) < 0 },
                  "synthetic sessions: \(synthetic.rows) rows in \(groups.count) snapshots, ids negative (never a real one)")
            let labels = groups.map { g in g.reduce(Float(0)) { $0 + value($1, SearchNet.Column.label) } }
            check(labels.allSatisfy { $0 <= 1 } && labels.contains(0) && labels.filter { $0 == 1 }.count > groups.count / 2,
                  "at most one label per snapshot; some with none (abandoned, not yet in the list)")
            check((0..<synthetic.rows).allSatisfy { r in (0..<SearchFeatures.count).allSatisfy { i in let v = value(r, i); return (i == 19 || i == 20) ? abs(v) <= 1 : (v >= 0 && v <= 1) } }
                  && (0..<synthetic.rows).allSatisfy { value($0, SearchNet.Column.weight) > 0 && value($0, SearchNet.Column.weight) <= 0.9 + 1e-4 },
                  "features in range, weights × 0.3")
            check((0..<synthetic.rows).contains { value($0, 24) == 1 } && (0..<synthetic.rows).contains { value($0, 26) > 0 } && (0..<synthetic.rows).contains { value($0, 13) > 0 },
                  "the rules' pick, streaks and pick statistics appear as in real sessions")
            check(SearchPretrain.weight(realCommits: 0) == 0.3 && near(SearchPretrain.weight(realCommits: 150), 0.15) && SearchPretrain.weight(realCommits: 300) == 0,
                  "synthetic weight 0.3 falls to 0 at 300 real commits")
            let empty = SearchPretrain.samples(sites: [], now: fake.now, weight: 0.3)
            check(empty.rows > 500, "an empty history: made-up hosts stand in (\(empty.rows) rows)")
            start = DispatchTime.now().uptimeNanoseconds
            let none = Trainer.Samples(values: [], rows: 0, inputWidth: SearchFeatures.count, targetWidth: SearchNet.targetWidth)
            let direct = await Task.detached { SearchNet.train(none, synthetic: synthetic, current: nil) }.value
            note("pretraining (debug build): \(synthetic.rows) synthetic rows generated in \(Int(generated)) ms, trained in \(Int(ms(start))) ms; holdout top-1 \(percent(direct?.evaluation.netTop1 ?? 0)) (rules \(percent(direct?.evaluation.ruleTop1 ?? 0))), calibration error \(direct?.evaluation.calibrationError ?? -1)")

            // Cold start through the predictor: the first training pretrains from history.
            let sites = pretrainSites
            SearchPredictor.historySites = { $0(sites) }
            outcomes = []
            predictor.learning.automatic = true
            predictor.learning.debounce = 0
            SearchPredictor.barChanged([search("g", typed: true)], typed: "g", in: model)
            SearchPredictor.barClosed(in: model)
            check(await until(60) { !self.outcomes.isEmpty }, "no net: the first training starts at once")
            predictor.learning.automatic = false
            let outcome = outcomes.first ?? nil
            check(outcome.map { $0.syntheticRows > 1_000 && $0.commits == 0 } ?? false && predictor.net != nil,
                  "…on synthetic sessions only (\(outcome?.syntheticRows ?? 0) rows): a net from the first keystroke")
            note("cold start training on the I/O queue: \(Int((predictor.lastTrainingSeconds ?? 0) * 1000)) ms (debug build), Platt a \(outcome?.a ?? 0), b \(outcome?.b ?? 0), θ \(outcome?.theta ?? 0)")
            func probabilities(_ typed: String, _ hosts: [String]) -> [Float?] {
                let rows = [search(typed, typed: true)] + hosts.map { host in
                    history("https://\(host)/", host, visits: Self.sites.first { $0.host == host }?.visits ?? 1)
                }
                SearchPredictor.barChanged(rows, typed: typed, in: model)
                defer { SearchPredictor.barClosed(in: model) }
                return [SearchPredictor.probability(for: searchURL(typed))] + hosts.map { SearchPredictor.probability(for: URL(string: "https://\($0)/")!) }
            }
            let gi = probabilities("gi", ["github.com", "gitlab.com"]).map { $0 ?? -1 }
            let goo = probabilities("goo", ["google.com"]).map { $0 ?? -1 }
            note("pretrained: \"gi\" p = \(gi.map { (($0 * 100).rounded()) / 100 }) (search, github, gitlab); \"goo\" p = \(goo.map { (($0 * 100).rounded()) / 100 })")
            check(gi.count == 3 && gi[1] > gi[2] && gi[1] > gi[0] && goo[1] > goo[0], "the pretrained net ranks the most visited host that the text prefixes first")
            files.drainForTesting()
            var found: [String] = []
            for name in directoryFiles {
                guard let data = try? Data(contentsOf: Predict.directory.appendingPathComponent(name)) else { continue }
                for needle in ["zebracorn", "github.com", "google"] where data.range(of: Data(needle.utf8)) != nil { found.append(name + ": " + needle) }
            }
            check(directoryFiles.contains("search.net") && found.isEmpty, "the history's hosts appear in no file (\(directoryFiles.joined(separator: ", ")))")
            predictor.learning.debounce = SearchPredictor.Learning().debounce
            SearchPredictor.historySites = { $0([]) }
        }

        // MARK: Bench

        /// A simulated user with habits the rules can't see: "ne" → news A in the morning, news B
        /// in the evening; "gi" → GitLab at work, GitHub otherwise; three searches they always
        /// finish from a suggestion; sites by visits, typed until they are the first history hit;
        /// one-off searches typed out; 12 % abandoned.
        struct SimSession {
            var steps: [(String, [Suggestion])] = []
            var commit: Suggestion?
            var date: Date
        }

        func simSessions(_ count: Int, seed: UInt64, startDay: Int) -> [SimSession] {
            var random = TinyNet.Random(seed: seed)
            func uniform() -> Float { random.nextFloat() }
            func pick<T>(_ items: [T]) -> T { items[min(items.count - 1, Int(uniform() * Float(items.count)))] }
            let words = ["weather", "recipe", "train", "music", "maps", "cinema", "football", "stock", "yoga", "flights", "hotel", "pizza", "translate", "bus"]
            let recurring = ["jensen huang", "swift async", "kite browser"]
            let totalVisits = Self.sites.reduce(0) { $0 + $1.visits }
            func rows(_ typed: String, at date: Date, suggest: [String] = []) -> [Suggestion] {
                let isURL = typed.contains(".") && !typed.contains(" ")
                var out = [isURL ? Suggestion(kind: .url, title: typed, subtitle: "Open", url: URLFixup.url(from: typed)) : search(typed, typed: true)]
                if !isURL {
                    var suggestions = suggest.filter { $0.hasPrefix(typed) && $0 != typed }
                    for word in words + recurring where word.hasPrefix(typed) && word != typed && !suggestions.contains(word) { suggestions.append(word) }
                    out += suggestions.prefix(3).map { search($0) }
                }
                out += Self.sites.filter { $0.host.hasPrefix(typed) }.sorted { $0.visits > $1.visits }.prefix(4).map {
                    history("https://\($0.host)/", $0.host, visits: $0.visits, last: date.addingTimeInterval(-3_600))
                }
                return out
            }
            var out: [SimSession] = []
            for i in 0..<count {
                let day = startDay + i / 6
                let draw = uniform()
                var s = SimSession(date: date(day: day, hour: 12))
                func typeOut(_ text: String, upTo n: Int, suggest: [String] = []) {
                    let chars = Array(text)
                    s.steps = (1...max(1, min(n, chars.count))).map { k in let t = String(chars[0..<k]); return (t, rows(t, at: s.date, suggest: suggest)) }
                }
                if draw < 0.18 {
                    let morning = uniform() < 0.5
                    s.date = date(day: day, hour: morning ? 8 + Int(uniform() * 3) : 19 + Int(uniform() * 3), minute: Int(uniform() * 59))
                    typeOut("ne", upTo: 2 + (uniform() < 0.3 ? 1 : 0))
                    let host = morning ? "news-a.example" : "news-b.example"
                    s.commit = history("https://\(host)/", host, visits: 1)
                } else if draw < 0.30 {
                    let weekday = (day % 7) < 5
                    let hour = 7 + Int(uniform() * 15)
                    s.date = date(day: day, hour: hour, minute: Int(uniform() * 59))
                    typeOut("git", upTo: 2 + (uniform() < 0.5 ? 1 : 0))
                    let host = weekday && hour >= 10 && hour < 17 ? "gitlab.com" : "github.com"
                    s.commit = history("https://\(host)/", host, visits: 1)
                } else if draw < 0.45 {
                    s.date = date(day: day, hour: Int(uniform() * 24), minute: Int(uniform() * 59))
                    let query = pick(recurring)
                    typeOut(query, upTo: 3 + Int(uniform() * 4), suggest: [query])
                    s.commit = search(query)
                } else if draw < 0.70 {
                    s.date = date(day: day, hour: Int(uniform() * 24), minute: Int(uniform() * 59))
                    var choice = Int(uniform() * Float(totalVisits))
                    let site = Self.sites.first { choice -= $0.visits; return choice < 0 } ?? Self.sites[0]
                    let host = Array(site.host)
                    var n = 1
                    while n < host.count {
                        let prefix = String(host[0..<n])
                        if n >= 2, Self.sites.filter({ $0.host.hasPrefix(prefix) }).max(by: { $0.visits < $1.visits })?.host == site.host { break }
                        n += 1
                    }
                    if uniform() < 0.3 { n = min(host.count, n + 1) }
                    typeOut(site.host, upTo: n)
                    s.commit = history("https://\(site.host)/", site.host, visits: 1)
                } else if draw < 0.88 {
                    s.date = date(day: day, hour: Int(uniform() * 24), minute: Int(uniform() * 59))
                    let query = pick(words)
                    typeOut(query, upTo: query.count)
                    s.commit = search(query, typed: true)
                } else {
                    s.date = date(day: day, hour: Int(uniform() * 24), minute: Int(uniform() * 59))
                    typeOut(uniform() < 0.5 ? pick(words) : pick(Self.sites).host, upTo: 2 + Int(uniform() * 2))
                }
                out.append(s)
            }
            return out
        }

        /// A logged session as the bench reads it back.
        struct Logged {
            var rows: Range<Int>
            var groups: [Range<Int>]
            var keys: [[String]]
            var opened: String?
            /// Seconds between keys, then from the last key to Return / closing.
            var gaps: [Double]
            var returnAfter: Double
        }

        /// Drives the predictor with `sessions` (rules ranking, no net) and reads back what was logged.
        func record(_ sessions: [SimSession], seed: UInt64, startRow: Int = 0) -> [Logged] {
            var random = TinyNet.Random(seed: seed)
            func logNormal(_ median: Double, _ sigma: Double) -> Double {
                let u1 = Double(random.nextFloat()), u2 = Double(random.nextFloat())
                let z = (-2 * log(max(u1, 1e-7))).squareRoot() * cos(2 * Double.pi * u2)
                return median * exp(sigma * z)
            }
            var logged: [(keys: [[String]], opened: String?, gaps: [Double], returnAfter: Double)] = []
            var current: (keys: [[String]], opened: String?)?
            predictor.onLoggedForTesting = { keys, opened in current = (keys, opened) }
            for session in sessions {
                fake.now = session.date
                current = nil
                let gaps = session.steps.dropFirst().map { _ in max(0.04, logNormal(0.16, 0.45)) }
                self.session(session.steps, commit: session.commit)
                if let current { logged.append((current.keys, current.opened, gaps, max(0.08, logNormal(0.3, 0.4)))) }
            }
            predictor.onLoggedForTesting = nil
            var out: [Logged] = []
            var row = startRow
            for entry in logged {
                var groups: [Range<Int>] = []
                for keys in entry.keys { groups.append(row..<(row + keys.count)); row += keys.count }
                out.append(Logged(rows: (groups.first?.lowerBound ?? row)..<row, groups: groups, keys: entry.keys, opened: entry.opened,
                                  gaps: entry.gaps, returnAfter: entry.returnAfter))
            }
            return out
        }

        /// One way of ranking a snapshot: probabilities per candidate (nil: the rules).
        enum Way { case rules, v1(TinyNet, theta: Float), v2(TinyNet, a: Float, b: Float, theta: Float) }

        func probabilities(_ way: Way, _ samples: Trainer.Samples, _ group: Range<Int>) -> [Float] {
            switch way {
            case .rules: return []
            case .v1(let net, _): return Trainer.outputs(of: net, on: samples, rows: group).map(TinyNet.sigmoid)
            case .v2(let net, let a, let b, _):
                return SearchNet.probabilities(of: net, on: samples, rows: group).map { SearchNet.calibrated($0, a: a, b: b) }
            }
        }

        /// #1 and whether it loads hidden, as `SearchPredictor.decide` would (v1: schema 1's rule).
        func decide(_ way: Way, _ samples: Trainer.Samples, _ group: Range<Int>, _ p: [Float]) -> (top: Int, load: Bool) {
            func value(_ row: Int, _ column: Int) -> Float { samples.values[row * SearchNet.width + column] }
            func mayLoad(_ i: Int) -> Bool { samples.values.withUnsafeBufferPointer { SearchNet.mayLoad($0.baseAddress! + (group.lowerBound + i) * SearchNet.width) } }
            switch way {
            case .rules:
                let top = group.firstIndex { value($0, SearchNet.Column.ruleTop) == 1 }.map { $0 - group.lowerBound } ?? 0
                return (top, value(group.lowerBound + top, 24) == 1)
            case .v1(_, let theta):
                let order = p.indices.sorted { p[$0] > p[$1] }
                let p1 = p[order[0]], p2 = order.count > 1 ? p[order[1]] : 0
                return (order[0], mayLoad(order[0]) && p1 >= theta && (p1 - p2 >= 0.15 || p1 >= 0.8))
            case .v2(_, _, _, let theta):
                let order = p.indices.sorted { p[$0] > p[$1] }
                return (order[0], mayLoad(order[0]) && SearchNet.loadsFirst(p1: p[order[0]], p2: 0, theta: theta))
            }
        }

        struct Metrics {
            var top1: [Float] = [0, 0, 0, 0]
            var counted: [Float] = [0, 0, 0, 0]
            var ece: Float?
            var loads = 0, used = 0, commits = 0
            var saved = 0.0
            func share(_ i: Int) -> String { counted[i] > 0 ? "\(Int((top1[i] / counted[i] * 100).rounded())) %" : "-" }
            var line: String {
                "top-1 \(share(0)) (1–2 characters \(share(1)), 3–4 \(share(2)), 5+ \(share(3))), calibration error \(ece.map { String(format: "%.3f", $0) } ?? "-"), "
                    + "\(String(format: "%.2f", Double(loads) / Double(max(1, commits)))) hidden loads per commit, \(loads > 0 ? used * 100 / loads : 0) % used, saved \(Int(saved / Double(max(1, commits)) * 1000)) ms per commit"
            }
        }

        /// Top-1 by typed length, calibration, and the typing replay: each text's decision acts
        /// after the pause unless the next key comes first; a decision that loads nothing keeps
        /// the page; at Return the opened page loading hidden saves min(lead, 600 ms).
        func measure(_ way: Way, _ samples: Trainer.Samples, _ sessions: [Logged]) -> Metrics {
            var m = Metrics()
            var allP: [Float] = [], allLabels: [Bool] = []
            let pagePause = predictor.timings.pagePause[.performance] ?? 0.05, searchPause = predictor.timings.searchPause[.performance] ?? 0.3
            for session in sessions {
                var current: String?, since = 0.0, t = 0.0
                for (k, group) in session.groups.enumerated() {
                    let keys = session.keys[k]
                    let label = session.opened.flatMap { keys.firstIndex(of: $0) }
                    let p = probabilities(way, samples, group)
                    let (top, load) = decide(way, samples, group, p)
                    if !p.isEmpty { allP += p; allLabels += keys.indices.map { $0 == label } }
                    if session.opened != nil, label != nil {
                        let length = Int((samples.values[group.lowerBound * SearchNet.width] * 20).rounded())
                        let bucket = length <= 2 ? 1 : (length <= 4 ? 2 : 3)
                        for b in [0, bucket] { m.counted[b] += 1; if top == label { m.top1[b] += 1 } }
                    }
                    let isSearch = samples.values[(group.lowerBound + top) * SearchNet.width + 7] == 1
                        || samples.values[(group.lowerBound + top) * SearchNet.width + 8] == 1
                    let next = k < session.gaps.count ? session.gaps[k] : session.returnAfter
                    let pause = isSearch ? searchPause : pagePause
                    if load, pause < next, keys[top] != current {
                        current = keys[top]
                        since = t + pause
                        m.loads += 1
                    }
                    t += next
                }
                guard let opened = session.opened else { continue }
                m.commits += 1
                if current == opened {
                    m.used += 1
                    m.saved += min(t - since, 0.6)
                }
            }
            if !allP.isEmpty { m.ece = Trainer.calibrationError(allP, labels: allLabels) }
            return m
        }

        /// Schema 1's samples from the same sessions: the last 3 snapshots of each commit,
        /// features 24–28 left out (0), no weights; abandoned sessions not logged.
        func v1Samples(_ samples: Trainer.Samples, _ sessions: [Logged]) -> Trainer.Samples {
            var values: [Float] = []
            for session in sessions where session.opened != nil {
                for group in session.groups.suffix(3) {
                    for row in group {
                        var r = Array(samples.values[(row * SearchNet.width)..<((row + 1) * SearchNet.width)])
                        for i in 24..<SearchFeatures.count { r[i] = 0 }
                        r[SearchNet.Column.weight] = 1
                        values += r
                    }
                }
            }
            return Trainer.Samples(values: values, rows: values.count / SearchNet.width, inputWidth: SearchFeatures.count, targetWidth: SearchNet.targetWidth)
        }

        /// Schema 1's θ: the lowest of 0.50…0.95 whose holdout loads (its margin rule) are ≥ 70 % right.
        func v1Theta(_ net: TinyNet, _ samples: Trainer.Samples) -> Float {
            let holdout = Trainer.holdout(of: samples, objective: SearchNet.objective)
            let groups = SearchNet.snapshots(in: samples, rows: holdout)
            var outcomes: [(Float, Float, Bool)] = []
            for group in groups {
                let p = Trainer.outputs(of: net, on: samples, rows: group).map(TinyNet.sigmoid)
                let order = p.indices.sorted { p[$0] > p[$1] }
                guard let first = order.first, samples.values.withUnsafeBufferPointer({ SearchNet.mayLoad($0.baseAddress! + (group.lowerBound + first) * SearchNet.width) }) else { continue }
                outcomes.append((p[first], order.count > 1 ? p[order[1]] : 0, samples.values[(group.lowerBound + first) * SearchNet.width + SearchNet.Column.label] == 1))
            }
            for step in 0...45 {
                let theta = 0.5 + Float(step) / 100
                let loads = outcomes.filter { $0.0 >= theta && ($0.0 - $0.1 >= 0.15 || $0.0 >= 0.8) }
                if loads.count >= 3, Float(loads.filter(\.2).count) / Float(loads.count) >= 0.7 { return theta }
            }
            return 0.95
        }

        /// Replays the training stream in order: each commit is scored by the net live then (the
        /// prequential record), and every `chunk` commits the net is retrained on everything so
        /// far. v2: from the pretrained net, listwise, synthetic rows mixed in while < 300
        /// commits; v1: from nothing, per-row BCE on schema 1's samples. Returns the final net,
        /// the record, and after how many commits the gate first opened.
        func replay(v2: Bool, _ samples: Trainer.Samples, _ sessions: [Logged], synthetic: (Int) -> Trainer.Samples?,
                    chunk: Int = 25) async -> (way: Way, record: SearchPredictorStats.Prequential, opened: Int?, trainings: Int, ms: Double) {
            var record = SearchPredictorStats.Prequential()
            var way: Way = .rules
            var opened: Int?
            var commits = 0, trainings = 0, spent = 0.0
            func train(upTo end: Int, realCommits: Int) async {
                let start = DispatchTime.now().uptimeNanoseconds
                let real = Trainer.Samples(values: Array(samples.values[0..<(end * SearchNet.width)]), rows: end,
                                           inputWidth: SearchFeatures.count, targetWidth: SearchNet.targetWidth)
                if v2 {
                    let current: TinyNet? = { if case .v2(let net, _, _, _) = way { return net }; return nil }()
                    let syntheticRows = synthetic(realCommits)
                    let snapshot = record
                    if let outcome = await Task.detached(operation: { SearchNet.train(real, synthetic: syntheticRows, current: current, prequential: snapshot) }).value {
                        way = .v2(outcome.net, a: outcome.a, b: outcome.b, theta: outcome.theta)
                    }
                } else {
                    let logged = sessions.filter { $0.rows.upperBound <= end }
                    let v1 = v1Samples(real, logged)
                    let current: TinyNet? = { if case .v1(let net, _) = way { return net }; return nil }()
                    let net = await Task.detached(operation: { () -> TinyNet? in
                        let start = current ?? TinyNet(sizes: SearchNet.sizes, seed: 1)
                        guard let result = Trainer.train(start, on: v1, loss: Trainer.binaryCrossEntropy) else { return current }
                        return Trainer.shouldAdopt(result, over: current, samples: v1, loss: Trainer.binaryCrossEntropy) ? result.net : current
                    }).value
                    if let net { way = .v1(net, theta: v1Theta(net, v1)) }
                }
                trainings += 1
                spent += ms(start)
            }
            if v2 { await train(upTo: 0, realCommits: 0) }
            for session in sessions {
                if case .rules = way {} else {
                    var scored: [SearchPredictorStats.Prequential.Snapshot] = []
                    let weights = session.groups.map { samples.values[$0.lowerBound * SearchNet.width + SearchNet.Column.weight] }
                    for (k, group) in session.groups.enumerated() {
                        let p = probabilities(way, samples, group)
                        let top = SearchNet.argmax(p) ?? 0
                        let mayLoad = samples.values.withUnsafeBufferPointer { SearchNet.mayLoad($0.baseAddress! + (group.lowerBound + top) * SearchNet.width) }
                        let ruleTop = group.firstIndex { samples.values[$0 * SearchNet.width + SearchNet.Column.ruleTop] == 1 }.map { $0 - group.lowerBound }
                        scored.append(.init(raw: p, calibrated: p, label: session.opened.flatMap { session.keys[k].firstIndex(of: $0) },
                                            ruleTop: ruleTop, weight: v2 ? weights[k] : 1, topMayLoad: mayLoad))
                    }
                    record.record(scored, abandoned: session.opened == nil)
                    if opened == nil, record.gateOpen { opened = commits }
                }
                if session.opened != nil {
                    commits += 1
                    if commits % chunk == 0 { await train(upTo: session.rows.upperBound, realCommits: commits) }
                }
            }
            return (way, record, opened, trainings, spent)
        }

        func bench() async {
            await forget()
            predictor.gateForTesting = false
            SearchPredictor.barChanged([search("x", typed: true)], typed: "x", in: model)
            SearchPredictor.barClosed(in: model)
            _ = await statsLoaded()
            let train = record(simSessions(400, seed: 21, startDay: 0), seed: 5)
            let test = record(simSessions(200, seed: 22, startDay: 80), seed: 6, startRow: train.last?.rows.upperBound ?? 0)
            let samples = files.samplesForTesting()
            let total = (train.last?.rows.upperBound ?? 0) + test.reduce(0) { $0 + $1.rows.count }
            check(samples.rows == total && test.first?.rows.lowerBound == train.last?.rows.upperBound,
                  "bench: the logged sessions read back in order (\(samples.rows) rows; \(train.filter { $0.opened != nil }.count) + \(test.filter { $0.opened != nil }.count) commits, \(train.filter { $0.opened == nil }.count + test.filter { $0.opened == nil }.count) abandoned)")
            guard samples.rows == total else { return }
            let sites = pretrainSites.filter { !$0.host.contains("zebracorn") }
            let now = fake.now
            let v1 = await replay(v2: false, samples, train, synthetic: { _ in nil })
            let v2 = await replay(v2: true, samples, train, synthetic: { commits in
                let weight = SearchPretrain.weight(realCommits: commits)
                return weight > 0 ? SearchPretrain.samples(sites: sites, now: now, weight: weight) : nil
            })
            let rules = measure(.rules, samples, test)
            let m1 = measure(v1.way, samples, test)
            let m2 = measure(v2.way, samples, test)
            let theta1: Float = { if case .v1(_, let t) = v1.way { return t }; return -1 }()
            let theta2: Float = { if case .v2(_, _, _, let t) = v2.way { return t }; return -1 }()
            note("bench, test stream of 200 sessions (simulated user, typing replay with page pause \(Int((predictor.timings.pagePause[.performance] ?? 0) * 1000)) ms, search \(Int((predictor.timings.searchPause[.performance] ?? 0) * 1000)) ms):")
            note("  rules:    " + rules.line)
            note("  v1-style: " + m1.line + "; θ \(theta1); gate: ≥ 300 commits by its rule (prequential net ≥ rules first after \(v1.opened.map(String.init) ?? "never") commits; at the end net \(percent(v1.record.netTop1)), rules \(percent(v1.record.ruleTop1)))")
            note("  v2:       " + m2.line + "; θ \(theta2); gate opened after \(v2.opened.map(String.init) ?? "never") commits (at the end net \(percent(v2.record.netTop1)), rules \(percent(v2.record.ruleTop1)))")
            note("  trainings (debug build, off the main thread): v1 \(v1.trainings) in \(Int(v1.ms)) ms, v2 \(v2.trainings) in \(Int(v2.ms)) ms (with synthetic rows while < 300 commits)")
            let reliability = v2.record.loadBins.map { "p≈\(String(format: "%.2f", $0.p)): \(Int(($0.right * 100).rounded())) % of \(Int($0.count.rounded()))" }
            note("  v2 would-be loads in the training stream, by calibrated p: \(reliability.joined(separator: ", "))")
            check(m2.top1[0] / max(1, m2.counted[0]) > rules.top1[0] / max(1, rules.counted[0]), "v2 ranks better than the rules on the test stream")
            check(m2.top1[0] / max(1, m2.counted[0]) >= m1.top1[0] / max(1, m1.counted[0]) - 0.03, "v2's top-1 within 3 points of v1-style's or better")
            check((m2.ece ?? 1) < 0.05, "v2 is calibrated: error \(m2.ece ?? -1) < 0.05")
            check(v2.opened.map { $0 < 300 } ?? false, "v2's prequential gate opens before 300 commits (after \(v2.opened ?? -1))")
            check(m2.saved >= rules.saved, "v2 saves at least as much time per commit as the rules")
            predictor.gateForTesting = nil
        }
    }
}
#endif
