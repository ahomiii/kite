#if DEBUG
import AppKit

/// Self-test of the slot allocator (docs/predict-nets/slots.md): `-KiteSlotAllocatorSelfTest
/// YES` in a background run (own data dir). Fixed mode against an independent copy of the
/// Preloader's rules on scripted and random sequences; learned against fixed on a simulated
/// workload; persistence, privacy, forget and Efficiency. Prints "SLOTS SELFTEST: n passed,
/// m failed"; exits 0 only when nothing failed. No network, no window.
@MainActor
enum SlotAllocatorSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteSlotAllocatorSelfTest") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 280) {
            print("  FAIL timed out")
            print("SLOTS SELFTEST: timed out")
            fflush(stdout)
            exit(1)
        }
        Predict.slotLearningForTesting = true   // the learned policy is what this test exercises
        Task { @MainActor in
            let runner = Runner()
            await runner.run()
            print("SLOTS SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor
    final class Runner {
        var passed = 0, failed = 0
        let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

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

        func run() async {
            await sleep(0.3)
            limits()
            ranked()
            outcomesDecide()
            scripted()
            randomAgainstReference()
            await simulated()
            await allocator()
            Preferences.shared.performanceMode = .efficiency
        }

        func request(_ id: Int, _ kind: SlotKind = .bar, host: UInt64 = 1, p: Float? = nil, search: Bool = false,
                     at seconds: Double = 0, needed: Double? = nil) -> SlotRequest {
            SlotRequest(id: id, kind: kind, hostKey: host, probability: p, isSearch: search, started: t0.addingTimeInterval(seconds),
                        lastNeeded: t0.addingTimeInterval(needed ?? seconds))
        }

        func ranked() {
            check([Float.nan, 0.099, 0.10, 0.199, 0.20, 0.499, 0.50, 1].map(PreloadTier.init)
                  == [.ignore, .ignore, .connect, .connect, .available, .available, .immediate, .immediate], "confidence tier boundaries")
            var policy = SlotPolicy(limits: .init(slots: 2, wokenTabs: 1), mode: .ranked)
            let weak = request(1, .predicted, p: 0.2)
            let held = request(2, .woken, p: 0.7)
            let press = request(3, .press)
            check(policy.admit(request(4, p: 0.15), held: [], now: t0) == .reject(.belowThreshold), "connection only")
            check(policy.admit(weak, held: [], now: t0) == .admit, "no cost veto for a free slot")
            check(policy.admit(request(5, p: 0.49), held: [weak, held], now: t0) == .reject(.capacity), "free slots only")
            check(policy.admit(request(6, p: 0.95), held: [held, weak], now: t0) == .admitEvicting([1]), "strong bar prediction beats weaker link")
            check(policy.admit(press, held: [held, weak], now: t0) == .admitEvicting([1]), "pressed link gets priority")
            check(policy.admit(request(7, p: 1), held: [press, request(8, .press)], now: t0) == .reject(.protectedPress), "press never evicted")
            check(policy.admit(request(9, .woken, p: 0.4), held: [held], now: t0) == .reject(.capacity), "wake cap shared with ranking")
            var ready = request(10, .bar, host: 11, p: 0.6)
            policy.noteLoadTime(hostKey: 11, kind: nil, seconds: 5)
            let value = policy.rank(ready)
            ready.progress = 1
            check(policy.rank(ready) == policy.confidence(of: ready) * 5 && policy.rank(ready) > value, "held work retains host and progress")
            policy.stats.kinds[Int(SlotKind.bar.rawValue)].headStart = 0.4
            ready.progress = 0
            check(abs(policy.rank(ready) - policy.confidence(of: ready) * 0.4) < 1e-6,
                  "the observed head start changes future ranking")
            check(PreloadMetrics.duration(from: 10, until: 15, milestone: 11) == 1 &&
                  PreloadMetrics.duration(from: 10, until: 15, milestone: nil) == 5 &&
                  PreloadMetrics.duration(from: 10, until: 15, milestone: 9) == 5, "head start ignores stale milestones and idle time")
        }

        /// What the user's outcomes teach the ranked policy.
        func outcomesDecide() {
            let predicted = Int(SlotKind.predicted.rawValue), hover = Int(SlotKind.hover.rawValue)
            func plain(_ id: Int) -> Bool { !SlotPolicy.explores(id, every: 20) }
            let dull = (1...400).filter(plain), lucky = (1...400).first { !plain($0) }!
            let a = dull[0], b = dull[1], c = dull[2]
            var policy = SlotPolicy(limits: .init(slots: 6), mode: .ranked)
            for i in 0..<60 { policy.stats.learn(request(1_000 + i, .predicted, p: 0.4), used: false, lead: 0, now: t0) }
            check(policy.tier(of: request(a, .predicted, p: 0.4)) < .available
                  && policy.admit(request(a, .predicted, p: 0.4), held: [], now: t0) == .reject(.belowThreshold),
                  "a source that is always wrong stops loading (it says 0.40, corrected \(String(format: "%.3f", policy.confidence(of: request(a, .predicted, p: 0.4)))))")
            check(policy.admit(request(lucky, .predicted, p: 0.4), held: [], now: t0) == .admit, "…but one in 20 still goes, to notice when it improves")
            check(policy.admit(request(lucky, .predicted, p: 0.15), held: [], now: t0) == .reject(.belowThreshold), "…never one its own source would not load")
            for i in 0..<60 { policy.stats.learn(request(2_000 + i, .hover), used: i % 20 == 0, lead: 0.3, now: t0) }
            check(policy.confidence(of: request(a, .hover)) < 0.15 && policy.admit(request(a, .hover), held: [], now: t0) == .admit,
                  "a hovered link still loads when hovers are seldom used")
            policy.stats.learn(request(3_000, .hover, p: 0.9), used: false, lead: 0, now: t0)
            check(policy.stats.kinds[hover].used + policy.stats.kinds[hover].unused == 60, "the base rate counts requests without a probability only")

            // The fit that diverged on the owner's Mac: 0.9 said for every hovered tab, 23 % used.
            var scores = [Float](repeating: -1.386, count: 42) + [Float](repeating: -0.847, count: 3)
            var labels = (0..<45).map { $0 < 4 }
            scores += [Float](repeating: 2.197, count: 172); labels += (0..<172).map { $0 < 39 }
            let (pa, pb) = Trainer.platt(scores: scores, labels: labels, prior: 2)
            let fitted = TinyNet.sigmoid(pa * 2.197 + pb)
            check(abs(fitted - 0.23) < 0.06, "Platt converges on saturated scores: 0.90 becomes \(String(format: "%.2f", fitted))")
            policy.stats.kinds[predicted].scores = [Float](repeating: -2, count: 100) + [Float](repeating: 2, count: 100)
            policy.stats.kinds[predicted].labels = [Bool](repeating: true, count: 100) + [Bool](repeating: false, count: 100)
            policy.stats.kinds[predicted].fit()
            check(policy.stats.kinds[predicted].plattA == 0 && abs(policy.stats.kinds[predicted].probability(0.9) - 0.5) < 0.01,
                  "a fit that would turn the order around becomes the overall rate")

            // The pointer on a third tab, two others only waiting out their grace.
            var tabs = SlotPolicy(limits: .init(slots: 6), mode: .ranked)
            var old = request(1, .woken, p: 0.9), older = request(2, .woken, p: 0.95)
            check(tabs.admit(request(dull[10], .woken), held: [old, older], now: t0) == .reject(.heldWorthMore), "two surer wakes keep their slots")
            old.lapsed = true
            check(tabs.admit(request(dull[11], .woken), held: [old, older], now: t0) == .admitEvicting([1]), "a lapsed wake makes room for the tab under the pointer")
            older.lapsed = true; older.isPress = true
            old.lapsed = false
            check(tabs.admit(request(dull[12], .woken), held: [old, older], now: t0) == .reject(.heldWorthMore), "…a protected one never does")

            // A site's share: guesses, then the pointer, then typing.
            var site = SlotPolicy(limits: .init(slots: 6), mode: .ranked)
            for i in 0..<6 { _ = site.admit(request(100 + i, .predicted, p: 0.6), held: [], now: t0) }
            check(site.admit(request(200, .predicted, p: 0.6), held: [], now: t0) == .reject(.rateSite), "guesses get half of a site's 12 a minute")
            for i in 0..<4 { check(site.admit(request(300 + i, .hover), held: [], now: t0) == .admit, "…hovers go on to 10 (\(7 + i))") }
            check(site.admit(request(310, .hover), held: [], now: t0) == .reject(.rateSite), "…then stop")
            check(site.admit(request(400, p: 0.6), held: [], now: t0) == .admit && site.admit(request(401, p: 0.6), held: [], now: t0) == .admit
                  && site.admit(request(402, p: 0.6), held: [], now: t0) == .reject(.rateSite), "…and typing has the last two")

            // A site that handles its own clicks.
            var own = SlotPolicy(limits: .init(slots: 6, sitePerMinute: 1_000), mode: .ranked)
            func link(_ id: Int, _ kind: SlotKind, host: UInt64 = 5, own: Bool = true) -> SlotRequest {
                var r = request(id, kind, host: host); r.ownLink = own; return r
            }
            for id in 5_000..<5_003 { _ = own.admit(link(id, .press), held: [], now: t0); own.dropped(id, reason: .unused, now: t0) }
            check(own.admit(link(a, .press), held: [], now: t0) == .admit, "three clicks not taken over: not enough to say")
            own.dropped(a, reason: .unused, now: t0)
            check(own.admit(link(b, .press), held: [], now: t0) == .reject(.handlesClicks)
                  && own.admit(link(c, .hover), held: [], now: t0) == .reject(.handlesClicks), "after four the site's links stop loading, pressed or hovered")
            check(own.admit(link(b, .press, host: 6), held: [], now: t0) == .admit && own.admit(link(c, .hover, own: false), held: [], now: t0) == .admit,
                  "…other sites and links to it from elsewhere go on")
            check(own.admit(link(lucky, .press), held: [], now: t0) == .admit, "…one in 20 tries again")
            var mixed = SlotPolicy(limits: .init(slots: 6, sitePerMinute: 1_000), mode: .ranked)
            for id in 6_000..<6_008 {
                _ = mixed.admit(link(id, .hover), held: [], now: t0); mixed.pressed(id)
                if id % 2 == 0 { mixed.used(id, now: t0) } else { mixed.dropped(id, reason: .unused, now: t0) }
            }
            check(!mixed.stats.handlesClicks(5) && mixed.stats.clicks?[5]?.missed == 4, "half taken over: the site keeps preloading (a hovered page that is then pressed counts)")

            // Stats of before the hover delay.
            var before = SlotStats()
            for i in 0..<40 { before.learn(request(i, .woken, p: 0.9), used: false, lead: 0, now: t0); before.learn(request(100 + i, .bar, p: 0.5), used: i % 10 == 0, lead: 1, now: t0) }
            before.clicks = [9: .init(taken: 0, missed: 5)]
            before.hostLoads[3] = 2
            before.migrate()
            check(before.kinds[Int(SlotKind.woken.rawValue)].scores.isEmpty && before.kinds[Int(SlotKind.bar.rawValue)].scores.count == 40
                  && before.hostLoads[3] == 2 && !before.handlesClicks(9), "older stats: the changed triggers and the clicks start over, the rest stays")
            var recent = SlotStats()
            for i in 0..<40 { recent.learn(request(i, .woken, p: 0.9), used: false, lead: 0, now: t0) }
            (recent.rules, recent.clicks) = (1, [9: .init(taken: 0, missed: 5)])
            recent.migrate()
            check(!recent.handlesClicks(9) && recent.kinds[Int(SlotKind.woken.rawValue)].scores.count == 40, "stats of rules 1: only the clicks start over")
            var late = SlotPolicy(limits: .init(slots: 6, sitePerMinute: 1_000), mode: .ranked)
            for id in 5_000..<5_008 { _ = late.admit(link(id, .press), held: [], now: t0); late.dropped(id, reason: Preloader.slotReason(.navigated), now: t0) }
            check(!late.stats.handlesClicks(5) && late.stats.clicks?[5] == nil, "clicks that opened the link themselves are not held against the site")
            let again = before.kinds[Int(SlotKind.bar.rawValue)].scores.count
            before.migrate()
            check(before.kinds[Int(SlotKind.bar.rawValue)].scores.count == again, "…once")
        }

        // MARK: Fixed

        func limits() {
            let gb: UInt64 = 1 << 30
            check(SlotPolicy.Limits.forMemory(32 * gb).slots == 6 && SlotPolicy.Limits.forMemory(24 * gb).slots == 6
                  && SlotPolicy.Limits.forMemory(16 * gb).slots == 4 && SlotPolicy.Limits.forMemory(8 * gb).slots == 2,
                  "slots by RAM: 6 from 24 GB, 4 from 16 GB, 2 below")
        }

        func scripted() {
            var policy = SlotPolicy(limits: SlotPolicy.Limits(slots: 6))
            var held = (1...6).map { request($0, host: UInt64($0), at: Double($0), needed: [5, 2, 6, 1.5, 4, 3][$0 - 1]) }
            for item in held { _ = policy.admit(item, held: [], now: item.started) }
            let decision = policy.admit(request(7, .predicted, host: 7, p: 0.01, at: 10), held: held, now: t0.addingTimeInterval(10))
            check(decision == .admitEvicting([4]), "fixed: full, the one needed longest ago goes (\(decision))")
            check(policy.evictionOrder(held, now: t0.addingTimeInterval(10)) == [4, 2, 6, 5, 1, 3], "fixed: eviction order by last needed")

            // Woken tabs: at most 2; a third evicts the older woken one even if a page is older.
            held = [request(1, .woken, host: 1, needed: 5), request(2, .woken, host: 2, needed: 3), request(3, .bar, host: 3, needed: 1)]
            let woken = policy.admit(request(8, .woken, host: 8, at: 20), held: held, now: t0.addingTimeInterval(20))
            check(woken == .admitEvicting([2]), "fixed: a third woken tab replaces the woken one needed longest ago (\(woken))")

            // Rate: no overall limit since Dec 11 (the 61st start goes too); the mechanism stays for
            // a limit set by hand: press exempt, the window slides.
            var open = SlotPolicy(limits: SlotPolicy.Limits(slots: 6))
            for i in 0..<60 { _ = open.admit(request(100 + i, .hover, host: UInt64(1_000 + i), at: Double(i) * 0.5), held: [], now: t0.addingTimeInterval(Double(i) * 0.5)) }
            check(open.admit(request(200, .hover, host: 5, at: 31), held: [], now: t0.addingTimeInterval(31)) == .admit,
                  "fixed: no overall limit a minute (the 61st start is admitted)")
            var rate = SlotPolicy(limits: SlotPolicy.Limits(slots: 6, perMinute: 60))
            for i in 0..<60 { _ = rate.admit(request(100 + i, .hover, host: UInt64(1_000 + i), at: Double(i) * 0.5), held: [], now: t0.addingTimeInterval(Double(i) * 0.5)) }
            check(rate.admit(request(200, .hover, host: 5, at: 31), held: [], now: t0.addingTimeInterval(31)) == .reject(.rateTotal),
                  "a limit set by hand (60): the 61st start in a minute is refused")
            check(rate.admit(request(201, .press, host: 5, at: 31), held: [], now: t0.addingTimeInterval(31)) == .admit,
                  "fixed: a pressed link is exempt")
            check(rate.admit(request(202, .hover, host: 5, at: 60.1), held: [], now: t0.addingTimeInterval(60.1)) == .admit,
                  "fixed: a start leaves the window after 60 s")

            var search = SlotPolicy(limits: SlotPolicy.Limits(slots: 6))
            for i in 0..<20 { _ = search.admit(request(300 + i, .bar, host: UInt64(2_000 + i), search: true, at: Double(i)), held: [], now: t0.addingTimeInterval(Double(i))) }
            check(search.admit(request(400, .result, host: 9, search: true, at: 21), held: [], now: t0.addingTimeInterval(21)) == .reject(.rateSearch)
                  && search.admit(request(401, .bar, host: 9, at: 21), held: [], now: t0.addingTimeInterval(21)) == .admit,
                  "fixed: 20 search results pages a minute, other pages still start")

            var site = SlotPolicy(limits: SlotPolicy.Limits(slots: 6))
            for i in 0..<12 { _ = site.admit(request(500 + i, .predicted, host: 77, at: Double(i)), held: [], now: t0.addingTimeInterval(Double(i))) }
            check(site.admit(request(600, .hover, host: 77, at: 13), held: [], now: t0.addingTimeInterval(13)) == .reject(.rateSite)
                  && site.admit(request(601, .press, host: 77, at: 13), held: [], now: t0.addingTimeInterval(13)) == .admit
                  && site.admit(request(602, .hover, host: 78, at: 13), held: [], now: t0.addingTimeInterval(13)) == .admit,
                  "fixed: 12 a minute per site (press exempt, other sites unaffected)")
        }

        /// The Preloader's fixed rules written independently: admit unless the rate says no; when
        /// full, the one needed longest ago goes (the oldest woken one for a third woken tab).
        struct Reference {
            var limits: SlotPolicy.Limits
            var starts: [(Double, Bool, UInt64)] = []

            mutating func admit(_ r: SlotRequest, held: [SlotRequest], now: Double) -> SlotAdmission {
                starts = starts.filter { now - $0.0 < 60 }
                if !r.isPress {
                    if starts.count >= limits.perMinute { return .reject(.rateTotal) }
                    if r.isSearch, starts.filter({ $0.1 }).count >= limits.searchPerMinute { return .reject(.rateSearch) }
                    if starts.filter({ $0.2 == r.hostKey }).count >= limits.sitePerMinute { return .reject(.rateSite) }
                }
                var pool = held
                var out: [Int] = []
                func oldest(_ candidates: [SlotRequest]) -> SlotRequest? { candidates.min { $0.lastNeeded < $1.lastNeeded } }
                if r.kind == .woken {
                    while pool.filter({ $0.kind == .woken }).count >= limits.wokenTabs, let victim = oldest(pool.filter { $0.kind == .woken }) {
                        out.append(victim.id); pool.removeAll { $0.id == victim.id }
                    }
                }
                while pool.count >= limits.slots, let victim = oldest(pool) {
                    out.append(victim.id); pool.removeAll { $0.id == victim.id }
                }
                if !r.isPress { starts.append((now, r.isSearch, r.hostKey)) }
                return out.isEmpty ? .admit : .admitEvicting(out)
            }
        }

        func randomAgainstReference() {
            for slots in [6, 4, 2] {
                let limits = SlotPolicy.Limits(slots: slots)
                var policy = SlotPolicy(limits: limits)
                var reference = Reference(limits: limits)
                var random = TinyNet.Random(seed: UInt64(slots))
                var held: [SlotRequest] = []
                var time = 0.0, same = 0, admitted = 0, total = 3_000
                for id in 0..<total {
                    time += Double(random.nextFloat()) * 1.2
                    let kind = SlotKind.allCases[Int(random.next() % 8)]
                    let r = request(id, kind, host: random.next() % 6, p: random.nextFloat(), search: random.nextFloat() < 0.3, at: time)
                    // Some held ones are needed again; some end (used or dropped).
                    held = held.map { item in
                        var item = item
                        if random.nextFloat() < 0.2 { item.lastNeeded = t0.addingTimeInterval(time) }
                        return item
                    }
                    held.removeAll { item in
                        guard random.nextFloat() < 0.15 else { return false }
                        policy.dropped(item.id, reason: .unused, now: t0.addingTimeInterval(time))
                        return true
                    }
                    let a = policy.admit(r, held: held, now: t0.addingTimeInterval(time))
                    let b = reference.admit(r, held: held, now: t0.addingTimeInterval(time).timeIntervalSinceReferenceDate)
                    if a == b { same += 1 }
                    switch a {
                    case .admit: held.append(r); admitted += 1
                    case .admitEvicting(let ids): held.removeAll { ids.contains($0.id) }; held.append(r); admitted += 1
                    case .reject: break
                    }
                    if held.count > slots { total = -1 }
                }
                check(same == 3_000 && total == 3_000,
                      "fixed (\(slots) slots): identical to the reference rules on 3,000 random requests (\(same) same, \(admitted) admitted)")
            }
        }

        // MARK: Simulated workload

        struct Source: Sendable {
            var kind: SlotKind
            var perMinute: Double
            /// True P(used): from the given probability, or a constant.
            var truth: @Sendable (Float?) -> Double
            var given: @Sendable (inout TinyNet.Random) -> Float?
            var lead: Double
            var search = false
        }

        nonisolated static let sources: [Source] = [
            Source(kind: .bar, perMinute: 6, truth: { Double($0!) }, given: { Float(0.2 + 0.75 * Double($0.nextFloat())) }, lead: 0.8),
            Source(kind: .bar, perMinute: 2, truth: { _ in 0.45 }, given: { _ in nil }, lead: 1.2, search: true),
            Source(kind: .hover, perMinute: 10, truth: { _ in 0.35 }, given: { _ in nil }, lead: 0.4),
            Source(kind: .press, perMinute: 4, truth: { _ in 0.9 }, given: { _ in nil }, lead: 0.15),
            Source(kind: .result, perMinute: 2, truth: { _ in 0.25 }, given: { _ in nil }, lead: 3, search: true),
            Source(kind: .next, perMinute: 3, truth: { _ in 0.06 }, given: { _ in nil }, lead: 20),
            // The link net is over-confident: true rate half of what it says.
            Source(kind: .predicted, perMinute: 12, truth: { 0.5 * Double($0!) }, given: { Float(0.05 + 0.55 * Double($0.nextFloat())) }, lead: 5),
            Source(kind: .newTab, perMinute: 1, truth: { 0.8 * Double($0!) }, given: { Float(0.3 + 0.6 * Double($0.nextFloat())) }, lead: 2.5),
            Source(kind: .woken, perMinute: 3, truth: { _ in 0.45 }, given: { _ in nil }, lead: 0.6),
        ]

        struct SimResult {
            var loads = 0, used = 0, wasted = 0, evictedBeforeUse = 0
            var saved = 0.0
            var savedPerLoad: Double { loads == 0 ? 0 : saved / Double(loads) }
            var summary: String {
                String(format: "loads %d, used %d, wasted %d (%.0f%%), saved %.0f s, %.0f ms per load", loads, used, wasted,
                       loads == 0 ? 0 : 100 * Double(wasted) / Double(loads), saved, 1000 * savedPerLoad)
            }
        }

        /// `minutes` of simulated browsing through `policy` (which learns online from its outcomes).
        nonisolated static func simulate(_ policy: inout SlotPolicy, minutes: Double, seed: UInt64) -> SimResult {
            var random = TinyNet.Random(seed: seed)
            func exponential(_ mean: Double) -> Double { -mean * log(max(1e-9, Double(random.nextFloat()))) }
            let hostLoads = (0..<40).map { _ in exp(log(1.0) + 0.6 * Double(random.nextFloat() * 2 - 1) * 1.7) }
            // Arrivals.
            struct Arrival { var time: Double; var source: Int; var host: Int; var p: Float?; var used: Bool; var end: Double }
            var arrivals: [Arrival] = []
            for (index, source) in sources.enumerated() {
                var time = 0.0
                while true {
                    time += exponential(60 / source.perMinute)
                    if time > minutes * 60 { break }
                    let p = source.given(&random)
                    let used = Double(random.nextFloat()) < source.truth(p)
                    let lead = source.lead * exp(0.5 * Double(random.nextFloat() * 2 - 1))
                    let end = time + (used ? lead : min(30, 1 + exponential(6)))
                    arrivals.append(Arrival(time: time, source: index, host: Int(random.next() % 40), p: p, used: used, end: end))
                }
            }
            arrivals.sort { $0.time < $1.time }
            let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
            var held: [Int: (request: SlotRequest, arrival: Arrival)] = [:]
            var result = SimResult()
            var pending: [(time: Double, id: Int)] = []   // outcomes, kept sorted
            func settle(until time: Double) {
                while let first = pending.first, first.time <= time {
                    pending.removeFirst()
                    guard let item = held.removeValue(forKey: first.id) else { continue }
                    let now = t0.addingTimeInterval(first.time)
                    if item.arrival.used {
                        result.used += 1
                        result.saved += min(hostLoads[item.arrival.host], first.time - item.arrival.time)
                        policy.used(first.id, now: now)
                    } else {
                        result.wasted += 1
                        policy.dropped(first.id, reason: .unused, now: now)
                    }
                }
            }
            for (id, arrival) in arrivals.enumerated() {
                settle(until: arrival.time)
                let source = sources[arrival.source]
                let now = t0.addingTimeInterval(arrival.time)
                let request = SlotRequest(id: id, kind: source.kind, hostKey: UInt64(arrival.host + 1), probability: arrival.p,
                                          isSearch: source.search, started: now)
                switch policy.admit(request, held: held.values.map(\.request), now: now) {
                case .reject: continue
                case .admit: break
                case .admitEvicting(let ids):
                    for victim in ids {
                        if let item = held.removeValue(forKey: victim) {
                            result.wasted += 1
                            if item.arrival.used { result.evictedBeforeUse += 1 }
                        }
                        policy.dropped(victim, reason: .evicted, now: now)
                    }
                }
                result.loads += 1
                held[id] = (request, arrival)
                policy.noteLoadTime(hostKey: request.hostKey, kind: source.kind, seconds: hostLoads[arrival.host])
                let index = pending.firstIndex { $0.time > arrival.end } ?? pending.count
                pending.insert((arrival.end, id), at: index)
            }
            settle(until: .infinity)
            return result
        }

        func simulated() async {
            let lines = await Task.detached(priority: .utility) { () -> [(String, Bool, Bool, SlotPolicy.ReplayResult, SlotPolicy.ReplayResult)] in
                var out: [(String, Bool, Bool, SlotPolicy.ReplayResult, SlotPolicy.ReplayResult)] = []
                for slots in [6, 2] {
                    let limits = SlotPolicy.Limits(slots: slots)
                    var fixed = SlotPolicy(limits: limits, mode: .fixed)
                    var learned = SlotPolicy(limits: limits, mode: .learned)
                    let minutes = 180.0
                    let a = Runner.simulate(&fixed, minutes: minutes, seed: 11)
                    let b = Runner.simulate(&learned, minutes: minutes, seed: 11)
                    // The live switch: replay the fixed run's log through both.
                    let replayFixed = SlotPolicy.replay(fixed.stats.log, limits: limits, costs: fixed.costs, mode: .fixed)
                    let replayLearned = SlotPolicy.replay(fixed.stats.log, limits: limits, costs: fixed.costs, mode: .learned)
                    let text = "\(slots) slots, \(Int(minutes)) simulated minutes: fixed \(a.summary), used ones evicted before use \(a.evictedBeforeUse); learned \(b.summary), used ones evicted before use \(b.evictedBeforeUse)"
                    out.append((text, b.savedPerLoad > a.savedPerLoad, b.wasted < a.wasted, replayFixed, replayLearned))
                }
                return out
            }.value
            for (index, line) in lines.enumerated() {
                let slots = index == 0 ? 6 : 2
                note(line.0)
                note("replay of the fixed run's last \(SlotStats.logLimit) events: fixed \(line.3); learned \(line.4)")
                check(line.1, "learned (\(slots) slots): more time saved per load than fixed")
                check(line.2, "learned (\(slots) slots): fewer wasted loads than fixed")
                check(line.4.value > line.3.value, "learned (\(slots) slots): the replay check would switch it on")
            }
        }

        // MARK: The main-actor allocator

        func allocator() async {
            let allocator = SlotAllocator.shared
            Preferences.shared.performanceMode = .efficiency
            allocator.noteLoadTime(url: URL(string: "https://slow.example/")!, seconds: 3)
            allocator.flushForTesting()
            check(!FileManager.default.fileExists(atPath: allocator.fileURLForTesting.path), "Efficiency: nothing learned or written")

            Preferences.shared.performanceMode = .performance
            NavJournal.shared.prepare()
            _ = await until(3) { NavJournal.shared.salt != nil }
            _ = allocator.admit(request(1, .bar, host: allocator.hostKey(URL(string: "https://slow.example/a")!)), held: [], now: Date())
            _ = await until(3) { allocator.loadedForTesting }
            check(allocator.mode == .fixed, "allocator: starts in fixed mode")
            // Feed a simulated workload's outcomes: after 200 outcomes the replay check runs.
            var simulated = SlotPolicy(limits: allocator.limits)
            _ = Runner.simulate(&simulated, minutes: 30, seed: 5)
            var held: [Int: SlotRequest] = [:]
            var outcomes = 0
            for event in simulated.stats.log {
                let now = Date(timeIntervalSinceReferenceDate: event.time)
                switch event.kind {
                case .arrival:
                    guard let stored = event.request else { continue }
                    let r = SlotRequest(id: 10_000 + event.id, kind: stored.kind, hostKey: UInt64(bitPattern: stored.hostKey),
                                        probability: stored.probability, isSearch: stored.isSearch, isPress: stored.isPress,
                                        started: Date(timeIntervalSinceReferenceDate: stored.started))
                    switch allocator.admit(r, held: Array(held.values), now: now) {
                    case .reject: break
                    case .admit: held[r.id] = r
                    case .admitEvicting(let ids):
                        for id in ids { held[id] = nil; allocator.dropped(id, reason: .evicted, now: now) }
                        held[r.id] = r
                    }
                case .outcome:
                    guard held.removeValue(forKey: 10_000 + event.id) != nil else { continue }
                    if event.used == true { allocator.used(10_000 + event.id, now: now) } else {
                        allocator.dropped(10_000 + event.id, reason: event.used == false ? .unused : .evicted, now: now)
                    }
                    outcomes += 1
                }
            }
            allocator.noteLoadTime(url: URL(string: "https://slow.example/b")!, seconds: 2.5, kind: .bar)
            _ = await until(10) { allocator.mode == .learned }
            note("allocator: \(allocator.policy.stats.outcomes) outcomes; replay value fixed \(String(format: "%.1f", allocator.policy.stats.replayFixed)) s, learned \(String(format: "%.1f", allocator.policy.stats.replayLearned)) s; mode \(allocator.mode)")
            check(allocator.policy.stats.outcomes >= SlotAllocator.minOutcomes && allocator.mode == .learned,
                  "allocator: switched to learned by itself after \(SlotAllocator.minOutcomes) outcomes when the replay favoured it")
            let key = PredictHash.hostKey(URL(string: "https://slow.example/")!, salt: NavJournal.shared.salt!)
            check(allocator.policy.stats.replayRanked != nil, "allocator: the ranking in use is replayed too")
            check(abs(allocator.policy.stats.loadTime(hostKey: key, kind: .bar) - 2.5) < 1e-9, "allocator: load time per hashed host")

            allocator.flushForTesting()
            let data = (try? Data(contentsOf: allocator.fileURLForTesting)) ?? Data()
            let decoded = try? PropertyListDecoder().decode(SlotStats.self, from: data)
            check(decoded?.outcomes == allocator.policy.stats.outcomes && decoded?.mode == .learned
                  && decoded?.hostLoads[Int64(bitPattern: key)] == 2.5,
                  "allocator: stats round-trip through slots.stats (\(data.count) bytes)")
            // A file of the build before `barSearch`: one kind fewer, upgraded instead of started anew.
            if var older = decoded {
                older.kinds.removeLast()
                let reread = try? PropertyListDecoder().decode(SlotStats.self, from: PropertyListEncoder().encode(older))
                let upgraded = SlotStats.upgraded(reread)
                check(upgraded?.kinds.count == SlotKind.allCases.count && upgraded?.outcomes == older.outcomes
                      && upgraded.map { $0.kinds[Int(SlotKind.barSearch.rawValue)].used == $0.kinds[Int(SlotKind.bar.rawValue)].used
                                        && $0.kinds[Int(SlotKind.barSearch.rawValue)].plattA == $0.kinds[Int(SlotKind.bar.rawValue)].plattA } == true,
                      "allocator: a file from before the search kind keeps what it learned; search guesses start from the bar's")
                check(SlotStats.upgraded(decoded)?.kinds.count == SlotKind.allCases.count, "allocator: a current file is left as it is")
            }
            check(Preloader.slotKind(.bar, predicted: false, isSearch: true) == .barSearch && Preloader.slotKind(.bar, predicted: false) == .bar,
                  "allocator: the bar's search results pages learn apart from its pages")
            let leaks = ["slow", "example", "https"].filter { data.range(of: Data($0.utf8)) != nil || data.range(of: $0.data(using: .utf16LittleEndian)!) != nil }
            check(leaks.isEmpty, "privacy: no host or URL text in slots.stats \(leaks)")

            Predict.forget()
            NavJournal.shared.drainForTesting()
            await sleep(0.1)
            check(!FileManager.default.fileExists(atPath: allocator.fileURLForTesting.path) && allocator.policy.stats.outcomes == 0
                  && allocator.mode == .fixed, "forget: slots.stats removed, back to fixed with nothing learned")
            allocator.flushForTesting()
            check(!FileManager.default.fileExists(atPath: allocator.fileURLForTesting.path), "forget: nothing written back")
        }
    }
}
#endif
