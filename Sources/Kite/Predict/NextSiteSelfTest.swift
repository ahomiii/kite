#if DEBUG
import AppKit
import SQLite3

/// Self-test of the navigation journal and Net D (docs/predict-nets/netd.md):
/// `-KiteNextSiteSelfTest YES` in a background run (own data dir). Prints "ok"/"FAIL" lines,
/// the prequential scores of Net D and both baselines on a synthetic user, and
/// "NEXTSITE SELFTEST: n passed, m failed"; exits 0 only when nothing failed. No network,
/// no window.
@MainActor
enum NextSiteSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteNextSiteSelfTest") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 280) {
            print("  FAIL timed out")
            print("NEXTSITE SELFTEST: timed out")
            fflush(stdout)
            exit(1)
        }
        Task { @MainActor in
            let runner = Runner()
            await runner.run()
            print("NEXTSITE SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor
    final class Runner {
        var passed = 0, failed = 0
        let journal = NavJournal.shared

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name)") }
            fflush(stdout)
        }

        func note(_ text: String) { print("  ..   \(text)"); fflush(stdout) }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if condition() { return true }; await sleep(0.02) }
            return condition()
        }

        func records() async -> [NavRecord] {
            await withCheckedContinuation { continuation in journal.readAll { continuation.resume(returning: $0) } }
        }

        var directoryFiles: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: Predict.directory.path)) ?? []).sorted()
        }

        func setMode(_ mode: PerformanceMode) { Preferences.shared.performanceMode = mode }

        func run() async {
            await sleep(0.3)   // Predict.start has run
            Preferences.shared.searchSuggestions = false
            NextSiteNet.shared.timings.debounce = 3_600   // trainings only when the test asks
            gateAndBins()
            await efficiencyDoesNothing()
            await journalRoundTrip()
            await importSeeding()
            privacy()
            // A clean journal under a new salt for the synthetic user (its newest records must be
            // the synthetic ones).
            Predict.forget()
            journal.drainForTesting()
            journal.prepare()
            _ = await until(3) { self.journal.salt != nil }
            await synthetic()
            await endToEnd()
            privacy()
            await forget()
            setMode(.efficiency)
        }

        // MARK: Gate and bins

        func gateAndBins() {
            // The owner's scores on 2026-12-18: 92 right first picks each.
            func score(net1: Int = 92, net3: Int = 101, logLoss: Double = 508.8) -> NextSiteModel.Score {
                var s = NextSiteModel.Score()
                s.n = 181
                s.net1 = net1; s.tod1 = 92; s.freq1 = 92
                s.net3 = net3; s.tod3 = 100; s.freq3 = 102
                s.netLogLoss = logLoss; s.todLogLoss = 542.8
                return s
            }
            check(score().netEarned, "gate: opens on equal top-1 with the lower log loss")
            check(!score(logLoss: 560).netEarned && !score(logLoss: 542.8).netEarned, "gate: closed on equal top-1 with a higher or equal log loss")
            check(score(net1: 93, logLoss: 560).netEarned, "gate: opens on a higher top-1 whatever the log loss")
            check(!score(net1: 91).netEarned && !score(net3: 90).netEarned && !NextSiteModel.Score().netEarned,
                  "gate: closed on a lower top-1, a much lower top-3, or no navigations")

            check([0, 0.19, 0.2, 0.34, 0.35, 0.5, 0.74, 0.75, 1].map { NextSiteModel.Score.bin(of: $0) } == [0, 0, 1, 1, 2, 3, 3, 4, 4], "bins: edges")
            var s = score()
            check([0.1, 0.3, 0.4, 0.6, 0.9].allSatisfy { s.netLeads(at: $0) }, "bins: without data the gate decides")
            for i in 0..<10 {
                s.addToBin(p: 0.25, netRight: i < 3, ruleRight: i % 2 == 0)
                s.addToBin(p: 0.6, netRight: i != 4, ruleRight: i % 2 == 0)
                s.addToBin(p: 0.4, netRight: i == 7, ruleRight: i == 7)
            }
            check(!s.netLeads(at: 0.3) && s.netLeads(at: 0.7), "bins: the rule's pick where it was right more often, the net's where the net was")
            check(s.netLeads(at: 0.4) && s.netLeads(at: 0.1) && s.netLeads(at: 0.9), "bins: the net's pick on equal hits and in bins still empty")
            // 12 navigations won by the rule, then 12 by the net: recent ones weigh more.
            var turned = NextSiteModel.Score()
            for i in 0..<24 { turned.addToBin(p: 0.6, netRight: i >= 12, ruleRight: i < 12) }
            check(turned.netLeads(at: 0.6) && turned.bins[3].n < 24, "bins: older navigations fade")
            // Scored in two parts and added together, the same as one by one.
            var whole = NextSiteModel.Score(), first = whole, second = whole
            for i in 0..<30 {
                whole.addToBin(p: 0.6, netRight: i % 3 == 0, ruleRight: i % 4 == 0)
                if i < 11 { first.addToBin(p: 0.6, netRight: i % 3 == 0, ruleRight: i % 4 == 0) } else { second.addToBin(p: 0.6, netRight: i % 3 == 0, ruleRight: i % 4 == 0) }
            }
            first.add(second)
            check(abs(first.bins[3].n - whole.bins[3].n) < 1e-9 && abs(first.bins[3].net - whole.bins[3].net) < 1e-9
                  && abs(first.bins[3].rule - whole.bins[3].rule) < 1e-9, "bins: adding scores keeps the decay")
        }

        // MARK: Efficiency

        func efficiencyDoesNothing() async {
            setMode(.efficiency)
            let before = directoryFiles
            let tab = UUID()
            journal.expect(.typed, tabID: tab)
            journal.record(url: URL(string: "https://mail.example/inbox")!, previousURL: nil, tabID: tab)
            journal.noteTabSwitch(to: URL(string: "https://news.example/")!)
            NextSiteNet.shared.newTabGuess { _, _ in }
            await sleep(0.2)
            journal.drainForTesting()
            check(!directoryFiles.contains(NavJournal.fileName) && directoryFiles == before && journal.salt == nil,
                  "Efficiency: nothing recorded, no file touched (\(directoryFiles))")
            check(NextSiteNet.shared.prior(forHost: "mail.example") == nil, "Efficiency: no prior")
        }

        // MARK: Journal

        func journalRoundTrip() async {
            setMode(.performance)
            let tab = UUID(), other = UUID()
            let started = Date()
            // The first record goes through the queue's hashing path (salt not read yet).
            journal.expect(.typed, tabID: tab)
            journal.noteNavigationAction(.other, tabID: tab)   // the bar's own load keeps "typed"
            journal.record(url: URL(string: "https://Mail.Example/inbox?x=1#top")!, previousURL: nil, tabID: tab)
            check(await until(3) { self.journal.salt != nil }, "journal: salt read")
            journal.noteNavigationAction(.linkActivated, tabID: tab)
            journal.record(url: URL(string: "https://www.news-site.example/a?b=1")!,
                           previousURL: URL(string: "https://mail.example/inbox")!, tabID: tab)
            journal.noteTabSwitch(to: URL(string: "https://video.example/watch")!)
            journal.noteTabSwitch(to: URL(string: "https://video.example/other")!)   // same site: not recorded
            journal.record(url: URL(string: "https://bank.example/")!, how: .bookmark, previousURL: nil,
                           opener: URL(string: "https://mail.example/")!, tabID: other)
            journal.record(url: URL(string: "kite://newtab")!, how: .typed, previousURL: nil, tabID: other)   // not web
            journal.noteNavigationAction(.backForward, tabID: other)
            journal.record(url: URL(string: "http://plain.example/")!, previousURL: URL(string: "https://bank.example/")!, tabID: other)
            await sleep(0.1)
            journal.drainForTesting()
            let read = await records()
            let salt = journal.salt ?? 0
            func key(_ host: String) -> UInt64 { PredictHash.hostKey(bareHost: host, salt: salt) }
            check(read.count == 5, "journal: 5 records read back (\(read.count))")
            guard read.count == 5 else { return }
            check(read.map(\.how) == [.typed, .link, .tabSwitch, .bookmark, .backForward],
                  "journal: how each was opened (\(read.map(\.how)))")
            check(read[0].host == key("mail.example") && read[1].host == key("news-site.example") && read[2].host == key("video.example"),
                  "journal: bare host keys (case and www. folded)")
            check(read[0].url == PredictHash.urlKey(URL(string: "https://mail.example/inbox?x=1")!, salt: salt),
                  "journal: URL key without the fragment")
            check(read[1].previousHost == key("mail.example") && read[0].previousHost == 0 && read[3].opener == key("mail.example"),
                  "journal: previous host and opener")
            check(read.allSatisfy { abs($0.time - started.timeIntervalSinceReferenceDate) < 5 }
                  && read[0].utcOffset == TimeZone.current.secondsFromGMT(for: started) / 900 * 900,
                  "journal: time and UTC offset")
            check(journal.recentHosts == [key("plain.example"), key("bank.example")], "journal: last two hosts in memory")
            let encoded = NavJournal.encode(read[1])
            check(NavJournal.decodeAll((1, encoded)) == [read[1]], "journal: record encoding round-trips exactly")
        }

        // MARK: Import

        func importSeeding() async {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("KiteNextSiteImport-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appendingPathComponent("History")
            var db: OpaquePointer?
            sqlite3_open(file.path, &db)
            // 2025-03-03 09:00 UTC in Chrome's µs since 1601.
            let base: Int64 = (1_740_992_400 + 11_644_473_600) * 1_000_000
            let chainEnds: Int64 = 0x3000_0000
            let sql = """
                CREATE TABLE urls(id INTEGER PRIMARY KEY, url TEXT);
                CREATE TABLE visits(id INTEGER PRIMARY KEY, url INTEGER, visit_time INTEGER, transition INTEGER);
                INSERT INTO urls VALUES (1, 'https://mail.example/inbox'), (2, 'https://news.example/'), (3, 'https://ads.example/frame'),
                    (4, 'http://redirect.example/'), (5, 'file:///etc/hosts');
                INSERT INTO visits VALUES (1, 1, \(base), \(1 | chainEnds)), (2, 2, \(base + 60_000_000), \(0 | chainEnds)),
                    (3, 3, \(base + 61_000_000), \(3 | chainEnds)), (4, 4, \(base + 120_000_000), 268435456),
                    (5, 2, \(base + 180_000_000), \(8 | chainEnds)), (6, 5, \(base + 200_000_000), \(1 | chainEnds)),
                    (7, 2, \(base + 240_000_000), \(0 | chainEnds | 0x0100_0000));
                """
            sqlite3_exec(db, sql, nil, nil, nil)
            sqlite3_close(db)
            let source = BrowserImport.Source(id: "chrome/Test", browser: "Chrome", profile: "Test", engine: .chromium,
                                              directory: folder, hasBookmarks: false, hasHistory: true, needsAccess: false)
            let visits = (try? NavJournal.importVisits(from: source)) ?? []
            check(visits.map(\.how) == [.typed, .link, .reload, .backForward] && visits.map(\.bareHost) == ["mail.example", "news.example", "news.example", "news.example"],
                  "import: Chrome visits read with how they were opened, subframes, redirect hops and non-web left out (\(visits.map(\.how)))")
            check(visits.first.map { abs($0.time - (1_740_992_400 - 978_307_200)) < 1 } ?? false, "import: visit times")
            let before = await records().count
            journal.seed(visits)
            journal.drainForTesting()
            let after = await records()
            check(after.count == before + 4 && after.prefix(4).allSatisfy(\.imported) && after.first?.how == .typed,
                  "import: seeded records come first, marked imported (\(after.count - before) added)")
        }

        // MARK: Synthetic user

        /// A user with daily routines (mail at 9 then often calendar, news at 12, video at 21;
        /// Fridays cinema at 17 and games at 21; weekends different), plus noise and link clicks.
        struct User {
            static let routine = ["mail", "calendar", "news", "video", "chat", "docs", "shop", "cinema", "games", "weather", "bank"]
            static let noise = (0..<40).map { "site\($0)" }
            var random = TinyNet.Random(seed: 77)

            mutating func uniform() -> Double { Double(random.nextFloat()) }
            mutating func chance(_ p: Double) -> Bool { uniform() < p }
            mutating func noiseHost() -> String {
                // Zipf-like over 40 sites.
                let u = uniform()
                return Self.noise[min(39, Int(pow(u, 2.2) * 40))]
            }

            /// Day `day` (0 = a Monday): (local hour, host, how) of every navigation.
            mutating func day(_ day: Int) -> [(hour: Double, host: String, how: NavHow)] {
                let weekday = day % 7
                var out: [(Double, String, NavHow)] = []
                func jitter(_ hour: Double) -> Double { hour + (uniform() - 0.5) * 0.6 }
                func add(_ hour: Double, _ host: String, _ how: NavHow = .newTab) { out.append((jitter(hour), host, how)) }
                if weekday < 5 {
                    add(9, chance(0.85) ? "mail" : noiseHost())
                    if chance(0.7) { add(9.3, "calendar", .typed) }
                    add(10.5, chance(0.6) ? "docs" : "chat", .typed)
                    add(11, chance(0.5) ? "chat" : noiseHost(), .typed)
                    add(12.2, chance(0.8) ? "news" : "weather")
                    if weekday == 4 {
                        add(17, chance(0.7) ? "cinema" : noiseHost())
                        add(21, chance(0.7) ? "games" : "video")
                    } else {
                        add(15, chance(0.5) ? "docs" : noiseHost(), .typed)
                        add(21, chance(0.75) ? "video" : noiseHost())
                    }
                    if chance(0.3) { add(18, "bank", .bookmark) }
                } else {
                    add(10.5, chance(0.7) ? "news" : "weather")
                    add(15, chance(0.6) ? "shop" : noiseHost())
                    add(21, chance(0.6) ? "video" : "games")
                }
                for _ in 0..<(3 + Int(uniform() * 3)) { add(8 + uniform() * 15, noiseHost(), .typed) }
                // Link clicks after some of them (same site or a noise site): context, not targets.
                var links: [(Double, String, NavHow)] = []
                for (hour, host, _) in out where chance(0.6) {
                    links.append((hour + 0.05, chance(0.7) ? host : noiseHost(), .link))
                }
                return (out + links).sorted { $0.0 < $1.0 }
            }
        }

        /// Monday 2026-09-07 + `day`, at a local hour.
        func date(day: Int, hour: Double) -> Date {
            var parts = DateComponents()
            parts.year = 2026; parts.month = 9; parts.day = 7 + day
            parts.hour = 0
            let midnight = Calendar.current.date(from: parts)!
            return midnight.addingTimeInterval(min(23.99, max(0, hour)) * 3_600)
        }

        func syntheticRecords(days: Int, salt: UInt64) -> [NavRecord] {
            var user = User()
            var records: [NavRecord] = []
            var previous: UInt64 = 0
            for day in 0..<days {
                for item in user.day(day) {
                    let when = date(day: day, hour: item.hour)
                    let host = PredictHash.hostKey(bareHost: item.host + ".example", salt: salt)
                    let fromNewTab = item.how == .newTab
                    records.append(NavRecord(time: when.timeIntervalSinceReferenceDate.rounded(.down),
                                             utcOffset: TimeZone.current.secondsFromGMT(for: when) / 900 * 900,
                                             host: host, url: host &+ 1, previousHost: fromNewTab ? 0 : previous,
                                             opener: 0, how: item.how))
                    previous = host
                }
            }
            return records
        }

        var syntheticDays = 56
        var synthetic: [NavRecord] = []

        func synthetic() async {
            guard let salt = journal.salt else { check(false, "synthetic: salt"); return }
            synthetic = syntheticRecords(days: syntheticDays, salt: salt)
            let records = synthetic
            let net = TinyNet(sizes: NextSiteModel.sizes, seed: 1)
            check(net.parameterCount == 5_297, "Net D 114-32-49 has 5,297 parameters (\(net.parameterCount))")
            let events = NextSiteModel.events(records)
            let vocab = NextSiteModel.chooseVocabulary(records, previous: nil, now: records.last!.time)
            let limit = Trainer.Feedback.rowLimit(newRows: 1, current: net, extras: [:])
            let recent = NextSiteModel.samples(events, vocab: vocab, limit: limit)
            let all = NextSiteModel.samples(events, vocab: vocab)
            check(recent.rows == min(events.count, 512) && all.values.suffix(recent.values.count).elementsEqual(recent.values)
                  && Trainer.Feedback.rowLimit(newRows: 257, current: net, extras: [:]) == .max
                  && Trainer.Feedback.rowLimit(newRows: 1, current: net, extras: ["onlineSteps": 31]) == .max,
                  "online samples keep the same context and weights, full fits use all rows")
            let started = Date()
            // Prequential: retrain every 7 days from day 14 on everything before; score the next week.
            let result = await Task.detached(priority: .utility) { () -> (NextSiteModel.Score, [String], Double) in
                var total = NextSiteModel.Score()
                var lines: [String] = []
                var current: NextSiteModel.Predictor?
                var extras: [String: Float] = [:]
                var vocabs: [NextSiteModel.Vocabulary] = []
                let allEvents = NextSiteModel.events(records)
                for cut in stride(from: 14, to: 56, by: 7) {
                    let cutTime = records.first!.time + Double(cut) * 86_400 - 6 * 3_600
                    let end = cutTime + 7 * 86_400
                    let past = records.filter { $0.time < cutTime }
                    guard let outcome = NextSiteModel.train(past, current: current, currentExtras: extras, now: cutTime) else { continue }
                    current = outcome.predictor
                    extras = outcome.extras
                    vocabs.append(outcome.predictor.vocab)
                    let week = NextSiteModel.score(outcome.predictor, events: allEvents.filter { $0.time < end }, after: cutTime)
                    total.add(week)
                    lines.append("day \(cut): \(outcome.rows) rows, \(outcome.epochs) epochs, T \(String(format: "%.2f", outcome.predictor.temperature)), θ \(String(format: "%.2f", outcome.extras["theta"] ?? 0)); next week \(week.summary)")
                }
                var stability = 1.0
                for (a, b) in zip(vocabs, vocabs.dropFirst()) {
                    let same = zip(a.hosts, b.hosts).filter { $0 == $1 && $0 != 0 }.count
                    stability = min(stability, Double(same) / Double(max(1, a.filled)))
                }
                return (total, lines, stability)
            }.value
            for line in result.1 { note(line) }
            let score = result.0
            note("prequential total: \(score.summary)")
            note("training + scoring 6 weekly retrains: \(String(format: "%.1f", Date().timeIntervalSince(started))) s (debug build)")
            check(score.n > 300, "synthetic: \(score.n) navigations scored prequentially")
            check(score.net1 > score.tod1 && score.net1 > score.freq1,
                  "synthetic: Net D top-1 beats time-of-day and frequency (\(score.net1) vs \(score.tod1), \(score.freq1))")
            check(score.rate(score.net3) >= score.rate(score.tod3) - 0.02, "synthetic: Net D top-3 not worse than time-of-day's")
            check(score.netLogLoss < score.todLogLoss, "synthetic: Net D log loss below time-of-day's")
            check(result.2 >= 0.8, "synthetic: vocabulary slots stable across retrains (\(String(format: "%.0f%%", 100 * result.2)) kept at worst)")
        }

        // MARK: End to end

        func endToEnd() async {
            let service = NextSiteNet.shared
            if var e = NextSiteModel.events(synthetic).first {
                e.time = 600
                var cursor: [String: Float] = [:]
                NextSiteModel.markSeen([e], extras: &cursor)
                check(NextSiteModel.unseen([e], extras: cursor) == 0 && NextSiteModel.unseen([e, e], extras: cursor) == 1,
                      "two visits in one second score once each")
            }
            let firstPart = synthetic.filter { $0.time < synthetic.first!.time + 42 * 86_400 }
            journal.appendForTesting(firstPart)
            journal.drainForTesting()
            var outcome: NextSiteModel.Outcome?
            var done = false
            service.trainNowForTesting { outcome = $0; done = true }
            _ = await until(120) { done }
            check(outcome != nil, "end to end: first training (\(outcome?.rows ?? 0) rows, holdout scores \(outcome?.score.summary ?? "-"))")
            journal.appendForTesting(Array(synthetic.dropFirst(firstPart.count)))
            journal.drainForTesting()
            done = false
            service.trainNowForTesting { outcome = $0; done = true }
            _ = await until(120) { done }
            check(outcome != nil && service.acts, "end to end: earned after the second training (gate \(outcome?.gate ?? false); \(service.score.summary))")
            check(directoryFiles.contains("nextsite.net") && directoryFiles.contains("nextsite.vocab"), "end to end: net and vocabulary written")

            // A Tuesday at 9:00 after a weekend evening: mail first from a new tab page.
            func prior(_ host: String, day: Int, hour: Double, newTab: Bool = true) -> Float {
                let when = date(day: day, hour: hour)
                service.now = { when }
                return service.prior(forHost: host, fromNewTab: newTab) ?? -1
            }
            let mail = prior("mail.example", day: 57, hour: 9.05)
            let video = prior("www.video.example", day: 57, hour: 9.05)
            let unknown = prior("never-seen.example", day: 57, hour: 9.05)
            note("prior from a new tab page, Tuesday 9:05: mail \(String(format: "%.3f", mail)), video \(String(format: "%.3f", video)), an unseen host \(String(format: "%.4f", unknown))")
            check(mail > 0.3 && mail > video && unknown >= 0 && unknown < 0.05, "prior: mail likely at 9 on a weekday, an unseen host near 0")
            let evening = prior("video.example", day: 57, hour: 21), eveningGames = prior("games.example", day: 57, hour: 21)
            let friday = prior("games.example", day: 60, hour: 21), fridayVideo = prior("video.example", day: 60, hour: 21)
            let sunday = prior("shop.example", day: 62, hour: 15)
            note("prior from a new tab page: Tuesday 21:00 video \(String(format: "%.3f", evening)), games \(String(format: "%.3f", eveningGames)); Friday 21:00 games \(String(format: "%.3f", friday)), video \(String(format: "%.3f", fridayVideo)); Sunday 15:00 shop \(String(format: "%.3f", sunday))")
            check(evening > eveningGames && sunday > 0.2, "prior: video on weekday evenings, shop on Sunday afternoon")
            // Friday evenings (games 70 %, 8 Fridays in the data) are reported, not required.
            let mailKey = PredictHash.hostKey(bareHost: "mail.example", salt: journal.salt ?? 0)
            // Timing: one uncached context (features + forward + softmax), and a cached call.
            var sink: Float = 0
            let iterations = 2_000
            let dates = (0..<iterations).map { date(day: 57, hour: Double($0 % 24) + Double($0) / 1_000) }   // a new 10-minute slot each time
            var index = 0
            service.now = { dates[index] }
            var begin = DispatchTime.now().uptimeNanoseconds
            for i in 0..<iterations {
                index = i
                sink += service.prior(forHost: "mail.example") ?? 0
            }
            let uncached = Double(DispatchTime.now().uptimeNanoseconds - begin) / Double(iterations) / 1_000
            begin = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<iterations { sink += service.prior(forHost: "mail.example") ?? 0 }
            let cached = Double(DispatchTime.now().uptimeNanoseconds - begin) / Double(iterations) / 1_000
            // The net alone: features, forward pass, softmax.
            if let predictor = service.predictor {
                let workspace = TinyNet.Workspace(for: predictor.net)
                let event = NextSiteModel.Event(time: 0, localTime: 0, host: 0, context: .newTab, gap: 60, last: mailKey, last2: 0)
                begin = DispatchTime.now().uptimeNanoseconds
                for i in 0..<20_000 {
                    var e = event
                    e.localTime = Double(i) * 37
                    NextSiteModel.features(e, vocab: predictor.vocab, into: workspace.input.baseAddress!)
                    predictor.net.predict(workspace)
                    NextSiteModel.softmax(workspace.output.baseAddress!, temperature: predictor.temperature)
                    sink += workspace.output[0]
                }
                let net = Double(DispatchTime.now().uptimeNanoseconds - begin) / 20_000 / 1_000
                note("inference (features + forward + softmax): \(String(format: "%.2f", net)) µs; prior(forHost:) \(String(format: "%.1f", uncached)) µs in a new context, \(String(format: "%.2f", cached)) µs cached (debug build)")
                check(sink.isFinite && net < 50, "inference measured")
            }
            service.now = { self.date(day: 57, hour: 9.05) }

            // New tab guess: the host back to the most visited URL on it in history.
            for _ in 0..<3 { HistoryStore.shared.recordVisit(url: URL(string: "https://mail.example/inbox")!, title: "Inbox") }
            HistoryStore.shared.recordVisit(url: URL(string: "https://mail.example/settings")!, title: "Settings")
            HistoryStore.shared.recordVisit(url: URL(string: "https://video.example/")!, title: "Video")
            await sleep(0.3)
            var guess: (URL?, Float)?
            service.newTabGuess { guess = ($0, $1) }
            _ = await until(3) { guess != nil }
            note("new tab guess Tuesday 9:05: \(guess?.0?.absoluteString ?? "nil") at \(String(format: "%.2f", guess?.1 ?? 0)), θ \(String(format: "%.2f", service.theta))")
            check(guess?.0?.absoluteString == "https://mail.example/inbox", "new tab guess: mail's most visited page")
            service.now = { self.date(day: 58, hour: 3) }
            guess = nil
            service.newTabGuess { guess = ($0, $1) }
            _ = await until(3) { guess != nil }
            check(guess != nil && guess?.0 == nil, "new tab guess: nothing at 3 am (\(String(format: "%.2f", guess?.1 ?? 0)) < θ)")
            // Typed in the bar of a page, just after mail: calendar.
            let mailAt = date(day: 57, hour: 9.1)
            journal.appendForTesting([NavRecord(time: mailAt.timeIntervalSinceReferenceDate.rounded(.down),
                                                utcOffset: TimeZone.current.secondsFromGMT(for: mailAt) / 900 * 900,
                                                host: mailKey, url: mailKey &+ 1, previousHost: 0, opener: 0, how: .newTab)])
            let calendar = prior("calendar.example", day: 57, hour: 9.15, newTab: false)
            let mailAgain = prior("mail.example", day: 57, hour: 9.15, newTab: false)
            note("prior typed on a page after mail, Tuesday 9:09: calendar \(String(format: "%.3f", calendar)), mail \(String(format: "%.3f", mailAgain))")
            check(calendar > 0.3 && calendar > mailAgain, "prior: calendar typed right after mail")

            await binsOnDisk()
            service.now = { Date() }
        }

        /// The bins across a restart (Efficiency drops everything in memory, Performance reads the
        /// files again), and what a new tab page gets from them.
        func binsOnDisk() async {
            let service = NextSiteNet.shared
            let file = Predict.directory.appendingPathComponent("nextsite.net")
            journal.drainForTesting()
            guard let saved = TinyNet.load(contentsOf: file, schemaVersion: NextSiteModel.schemaVersion, sizes: NextSiteModel.sizes) else {
                check(false, "bins: net file read"); return
            }
            let before = service.score
            note("bins: \(before.binSummary)")
            check(before.bins.contains { $0.n > 0 } && NextSiteModel.Score(extras: saved.extras).bins == before.bins, "bins: written with the net")
            let online = ["Accepted", "Fits", "LossSum", "MS", "None", "RecentLoss", "Replay", "Rows", "Scored", "Skipped", "Steps"].map { "online" + $0 }
                + (1...6).map { "onlineRank\($0)" }
            check(Set(saved.extras.keys).union(online).count <= TinyNet.maxExtras,
                  "bins: the net file's extras fit (\(saved.extras.count) now, \(Set(saved.extras.keys).union(online).count) at most)")

            func reload(_ change: (inout [String: Float]) -> Void) async -> Bool {
                var extras = saved.extras
                change(&extras)
                setMode(.efficiency)
                try? saved.net.write(to: file, schemaVersion: NextSiteModel.schemaVersion, sampleCount: saved.sampleCount, extras: extras)
                guard service.predictor == nil, service.score == NextSiteModel.Score() else { return false }
                setMode(.performance)
                journal.prepare()
                service.load()
                return await until(5) { service.predictor != nil && self.journal.salt != nil }
            }
            func guess() async -> URL? {
                var answer: URL?, done = false
                service.now = { self.date(day: 57, hour: 9.05) }
                service.newTabGuess { url, _ in answer = url; done = true }
                _ = await until(3) { done }
                return answer
            }
            check(await reload { _ in } && service.score.bins == before.bins, "bins: the same after a restart")
            check(await reload { $0["gate"] = 0 } && service.acts, "gate: worked out again from the saved scores at load")
            // Every bin won by the rule: the gate stays open (priors), the rule picks the page.
            let ruleWins = await reload { for i in before.bins.indices { $0["binN\(i)"] = 3; $0["binNet\(i)"] = 1; $0["binRule\(i)"] = 2 } }
            let ruled = await guess()
            check(ruleWins && service.acts && ruled == nil && service.prior(forHost: "mail.example") != nil,
                  "bins: no new tab guess from the net where the rule did better, priors stay")
            let netWins = await reload { for i in before.bins.indices { $0["binN\(i)"] = 3; $0["binNet\(i)"] = 2; $0["binRule\(i)"] = 1 } }
            let guessed = await guess()
            check(netWins && guessed?.host == "mail.example", "bins: the net's guess where it did better")
            check(await reload { _ in }, "bins: restored")
        }

        // MARK: Privacy

        func privacy() {
            let texts = ["mail", "news", "video", "bank", "inbox", "example", "calendar", "plain"]
            var leaks: [String] = []
            for name in ["salt", NavJournal.fileName, "nextsite.net", "nextsite.vocab"] {
                guard let data = try? Data(contentsOf: Predict.directory.appendingPathComponent(name)) else { continue }
                for text in texts {
                    if data.range(of: Data(text.utf8)) != nil || data.range(of: text.data(using: .utf16LittleEndian)!) != nil {
                        leaks.append("\(name): \(text)")
                    }
                }
            }
            check(leaks.isEmpty, "privacy: no host or URL text in the journal or Net D's files \(leaks)")
        }

        // MARK: Forget

        func forget() async {
            let oldSalt = journal.salt
            Predict.forget()
            journal.drainForTesting()
            await sleep(0.1)
            let read = await records()
            check(read.isEmpty && journal.salt == nil && journal.recentHosts.isEmpty, "forget: journal empty, salt and memory gone")
            check(!directoryFiles.contains("nextsite.net") && !directoryFiles.contains("nextsite.vocab") && NextSiteNet.shared.predictor == nil
                  && NextSiteNet.shared.prior(forHost: "mail.example") == nil && NextSiteNet.shared.score == NextSiteModel.Score(),
                  "forget: Net D's files, scores, bins and state gone")
            journal.record(url: URL(string: "https://mail.example/")!, how: .typed, previousURL: nil)
            _ = await until(3) { self.journal.salt != nil }
            journal.drainForTesting()
            let again = await records()
            check(again.count == 1 && journal.salt != oldSalt, "forget: recording starts again under a new salt")
        }
    }
}
#endif
