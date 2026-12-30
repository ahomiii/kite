import Foundation

/// What a preload was started for (Preloader kinds).
enum SlotKind: UInt8, CaseIterable, Codable, Sendable {
    /// The address bar's #1; a new tab page's guess; the pointer resting on a link; a link
    /// being pressed; a search engine's first result; rel=next; a link the link net predicted;
    /// a sleeping tab woken ahead of time; the address bar's #1 when it is a search engine's
    /// results page (`barSearch`, since Dec 18: its outcomes are learned apart from the bar's
    /// pages, which a page of the same site can also put to use, `Preloader.hostToAdopt`).
    /// New kinds go at the end: the raw values index the saved statistics.
    case bar, newTab, hover, press, result, next, predicted, woken, barSearch

    /// The address bar's guess, a page or a search.
    var isBar: Bool { self == .bar || self == .barSearch }

    /// Its name in the per-kind counters (`Predict.count(kind:used:)`).
    var name: String {
        switch self {
        case .bar: return "bar"
        case .newTab: return "newTab"
        case .hover: return "hover"
        case .press: return "press"
        case .result: return "result"
        case .next: return "next"
        case .predicted: return "predicted"
        case .woken: return "woken"
        case .barSearch: return "barSearch"
        }
    }
}

/// What a prediction can do at its current confidence.
enum PreloadTier: Int, Comparable {
    case ignore, connect, available, immediate, pressed

    init(_ p: Float) {
        if !p.isFinite || p < 0.1 { self = .ignore }
        else if p < 0.2 { self = .connect }
        else if p < 0.5 { self = .available }
        else { self = .immediate }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

struct SlotRequest: Sendable, Equatable {
    /// The pointer is on it (a link, a sleeping tab) or the user picked it in tab search. What the
    /// user points at always qualifies; what Kite learned only decides who keeps a slot.
    var isDirect: Bool { isPress || kind == .hover || (kind == .woken && probability == nil) }
    /// A link of the page's own site: a site that handles its own clicks never takes a page over.
    var ownLink = false
    /// Its reason is gone and it only waits out its grace: it makes room first.
    var lapsed = false
    var progress: Double = 0
    var id: Int
    var kind: SlotKind
    /// Salted key of the bare host (`SlotAllocator.hostKey(_:)`).
    var hostKey: UInt64
    /// The source net's probability that it is used, if it gave one.
    var probability: Float?
    /// A search engine's results page (counts against the search limit, CAPTCHA risk).
    var isSearch: Bool
    /// A pressed link: exempt from the rate limits.
    var isPress: Bool
    var started: Date
    /// When the source last said it still wants it (eviction order of the fixed rules).
    var lastNeeded: Date

    init(id: Int, kind: SlotKind, hostKey: UInt64, probability: Float? = nil, isSearch: Bool = false,
         isPress: Bool = false, started: Date, lastNeeded: Date? = nil) {
        self.id = id
        self.kind = kind
        self.hostKey = hostKey
        self.probability = probability
        self.isSearch = isSearch
        self.isPress = isPress || kind == .press
        self.started = started
        self.lastNeeded = lastNeeded ?? started
    }
}

enum SlotAdmission: Equatable, Sendable {
    case admit
    /// Admit after the Preloader drops these (and reports them `dropped(id, .evicted)`).
    case admitEvicting([Int])
    case reject(SlotRejection)
}

enum SlotRejection: String, Sendable {
    /// 60 starts in the last minute (a pressed link is neither refused nor counted).
    case rateTotal
    /// 20 search results pages in the last minute.
    case rateSearch
    /// 12 starts on this site in the last minute.
    case rateSite
    /// Learned: expected time saved below its cost.
    case notWorthIt
    /// Learned: every slot holds something worth more.
    case heldWorthMore, belowThreshold, capacity, protectedPress
    /// This site handles clicks itself: pages loaded for its links are never taken over.
    case handlesClicks
}

enum SlotDropReason: UInt8, Codable, Sendable {
    /// Not used: replaced by another guess, its time ran out, the bar opened something else.
    case replaced, unused
    /// Censored (whether it would have been used is unknown): evicted for another, memory
    /// pressure, preloading turned off, the load failed.
    case evicted, memoryPressure, disallowed, failed

    var censored: Bool {
        switch self {
        case .replaced, .unused: return false
        case .evicted, .memoryPressure, .disallowed, .failed: return true
        }
    }
}

/// The slot allocator's logic (docs/predict-nets/slots.md), a value type with no I/O: the
/// main-actor `SlotAllocator` persists it, the self-test simulates with it.
///
/// Production uses `.ranked`: confidence corrected by the user's own outcomes, times the expected
/// head start. The two others are replayed against it (`SlotAllocator.considerCheck`).
/// - `.fixed` admits unless the rate says no (previously 60
///   starts a minute, 20 search results pages, 12 per site; a pressed link exempt); when the
///   slots are full (6 / 4 / 2 by RAM, at most 2 woken tabs) the one needed longest ago goes.
/// - `.learned`: the same hard limits, and value = P(used) × expected time saved − cost.
///   A request worth ≤ 0 is rejected (one in 20 is admitted anyway to keep learning); when
///   full, the least valuable held one goes, unless it is worth more than the request.
struct SlotPolicy: Sendable {
    enum Mode: UInt8, Codable, Sendable { case fixed, learned, ranked }

    struct Limits: Sendable, Equatable {
        var slots: Int
        var wokenTabs = 2
        /// No overall limit since Dec 11 (the owner's rule; it was 60 a minute).
        var perMinute = Int.max
        var searchPerMinute = 20
        var sitePerMinute = 12

        /// How many starts a minute a site may have had for one more of this kind (not `.fixed`).
        /// Guesses stop first, then what the pointer is on; the rest is kept for typing.
        func siteShare(_ request: SlotRequest) -> Int {
            switch request.kind {
            case .bar, .barSearch: return sitePerMinute
            case .predicted, .next, .result, .newTab: return max(1, sitePerMinute / 2)
            case .woken where !request.isDirect: return max(1, sitePerMinute / 2)
            case .hover, .woken, .press: return max(1, sitePerMinute * 5 / 6)
            }
        }

        /// 6 slots from 24 GB of RAM, 4 from 16 GB, 2 below.
        static func forMemory(_ bytes: UInt64) -> Limits {
            let gb = Double(bytes) / 1_073_741_824
            return Limits(slots: gb >= 23.5 ? 6 : gb >= 15.5 ? 4 : 2)
        }
    }

    /// Costs, in seconds of the user's time a load must be expected to save.
    struct Costs: Sendable {
        /// A hidden page (memory, energy, the network): 150 ms.
        var page: Double = 0.15
        /// A woken tab: 200 ms.
        var woken: Double = 0.2
        /// A search results page: + 150 ms × (1 + search pages started in the last minute / 10).
        var search: Double = 0.15
        /// Admit one in `explore` requests the value rejects (deterministic by id).
        var explore = 20
    }

    var mode: Mode = .fixed
    var limits: Limits
    var costs = Costs()
    var stats = SlotStats()

    /// Starts in the last minute (not persisted).
    private var starts: [(time: Date, search: Bool, host: UInt64)] = []
    /// What was admitted and has no outcome yet.
    private(set) var live: [Int: SlotRequest] = [:]

    init(limits: Limits, mode: Mode = .fixed) {
        self.limits = limits
        self.mode = mode
    }

    // MARK: Admission

    mutating func admit(_ request: SlotRequest, held: [SlotRequest], now: Date) -> SlotAdmission {
        starts.removeAll { now.timeIntervalSince($0.time) >= 60 }
        for item in held { live[item.id]?.lastNeeded = item.lastNeeded }
        if !request.isPress {
            if starts.count >= limits.perMinute { return .reject(.rateTotal) }
            if request.isSearch, starts.lazy.filter(\.search).count >= limits.searchPerMinute { return .reject(.rateSearch) }
            let share = mode == .fixed ? limits.sitePerMinute : limits.siteShare(request)
            if starts.lazy.filter({ $0.host == request.hostKey }).count >= share { return .reject(.rateSite) }
        }
        // One in `explore` goes through anyway, so what stopped being useful can prove itself again.
        let chance = Self.explores(request.id, every: costs.explore)
        if mode != .fixed, request.ownLink, !chance, stats.handlesClicks(request.hostKey) { return .reject(.handlesClicks) }
        var evict: [Int] = []
        let others = held.filter { $0.id != request.id }
        switch mode {
        case .ranked:
            // The source wanted a load; the outcomes of earlier ones like it have the last word.
            let tier = tier(of: request)
            guard tier >= .available || (chance && PreloadTier(request.probability ?? 1) >= .available) else {
                return .reject(.belowThreshold)
            }
            let full = others.count >= limits.slots
            let wakeFull = request.kind == .woken && others.filter { $0.kind == .woken }.count >= limits.wokenTabs
            if full || wakeFull {
                guard tier >= .immediate else { return .reject(.capacity) }
                let eligible = others.filter { !$0.isPress && (!wakeFull || $0.kind == .woken) }
                guard let victim = eligible.min(by: { $0.lapsed != $1.lapsed ? $0.lapsed : rank($0) < rank($1) }) else {
                    return .reject(.protectedPress)
                }
                guard request.isPress || (victim.lapsed && request.isDirect) || rank(request) > rank(victim) else { return .reject(.heldWorthMore) }
                evict = [victim.id]
            }
        case .fixed:
            evict = victims(for: request, held: others) { a, b in a.lastNeeded < b.lastNeeded }
        case .learned:
            let value = self.value(of: request, now: now, held: false)
            let explore = !request.isPress && chance
            if !request.isPress, value <= 0, !explore { return .reject(.notWorthIt) }
            let values = Dictionary(uniqueKeysWithValues: others.map { ($0.id, self.value(of: $0, now: now, held: true)) })
            evict = victims(for: request, held: others) { a, b in values[a.id]! < values[b.id]! }
            if !request.isPress, !explore, evict.contains(where: { values[$0]! >= value }) { return .reject(.heldWorthMore) }
        }
        if !request.isPress { starts.append((now, request.isSearch, request.hostKey)) }
        live[request.id] = request
        stats.logArrival(request, load: loadTime(request), now: now)
        return evict.isEmpty ? .admit : .admitEvicting(evict)
    }

    /// The held ones that must go for `request` to fit, first in `order` first.
    private func victims(for request: SlotRequest, held: [SlotRequest], order: (SlotRequest, SlotRequest) -> Bool) -> [Int] {
        var remaining = held.sorted(by: order)
        var out: [Int] = []
        if request.kind == .woken {
            while remaining.lazy.filter({ $0.kind == .woken }).count >= limits.wokenTabs,
                  let index = remaining.firstIndex(where: { $0.kind == .woken }) {
                out.append(remaining.remove(at: index).id)
            }
        }
        while remaining.count >= limits.slots, !remaining.isEmpty {
            out.append(remaining.removeFirst().id)
        }
        return out
    }

    /// Who goes first when room is needed: needed longest ago (fixed), least valuable (learned).
    func evictionOrder(_ held: [SlotRequest], now: Date) -> [Int] {
        switch mode {
        case .ranked:
            return held.filter { !$0.isPress }.sorted { rank($0) < rank($1) }.map(\.id)
        case .fixed:
            return held.sorted { $0.lastNeeded != $1.lastNeeded ? $0.lastNeeded < $1.lastNeeded : $0.id < $1.id }.map(\.id)
        case .learned:
            let values = held.map { ($0.id, value(of: $0, now: now, held: true)) }
            return values.sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0 < $1.0 }.map(\.0)
        }
    }

    /// Seconds of expected useful work. Already-completed work counts toward the
    /// head start. No fixed charge can veto a qualifying load into an empty slot.
    func rank(_ request: SlotRequest) -> Double {
        let kind = stats.kinds[Int(request.kind.rawValue)]
        let load = loadTime(request)
        let expected = kind.headStart ?? kind.expectedSaved(load: load, after: 0)
        let saved = min(load, max(expected, load * request.progress))
        return confidence(of: request) * saved
    }

    /// How sure Kite is: the source's probability as its past outcomes corrected it, or how often
    /// this kind was used when the source gives none.
    func confidence(of request: SlotRequest) -> Double { request.isPress ? 1 : probability(of: request) }

    func tier(of request: SlotRequest) -> PreloadTier {
        if request.isPress { return .pressed }
        return request.isDirect ? .immediate : PreloadTier(Float(confidence(of: request)))
    }

    #if DEBUG
    mutating func clearStarts() { starts.removeAll() }
    #endif

    static func explores(_ id: Int, every: Int) -> Bool {
        guard every > 0 else { return false }
        var x = UInt64(bitPattern: Int64(id)) &+ 0x9E37_79B9_7F4A_7C15
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
        x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
        return (x ^ (x >> 31)) % UInt64(every) == 0
    }

    // MARK: Outcomes

    /// The button went down on the link of a page that hovering or a prediction had started.
    mutating func pressed(_ id: Int) { live[id]?.isPress = true }

    mutating func used(_ id: Int, now: Date) {
        guard let request = live.removeValue(forKey: id) else { return }
        stats.learn(request, used: true, lead: now.timeIntervalSince(request.started), now: now)
    }

    mutating func dropped(_ id: Int, reason: SlotDropReason, now: Date) {
        guard let request = live.removeValue(forKey: id) else { return }
        if reason.censored {
            stats.logOutcome(id: id, used: nil, now: now)
        } else {
            stats.learn(request, used: false, lead: 0, now: now)
        }
    }

    mutating func noteLoadTime(hostKey: UInt64, kind: SlotKind?, seconds: Double) {
        stats.noteLoad(hostKey: hostKey, kind: kind, seconds: seconds)
    }

    // MARK: Value

    /// Calibrated P(used) of a request when it starts.
    func probability(of request: SlotRequest) -> Double {
        stats.kinds[Int(request.kind.rawValue)].probability(request.probability)
    }

    func loadTime(_ request: SlotRequest) -> Double {
        stats.loadTime(hostKey: request.hostKey, kind: request.kind)
    }

    /// P(used) × E[min(load time, lead)] − cost, in seconds. A held request's P(used) is
    /// conditioned on not having been used since it was last needed (the kind's lead times).
    func value(of request: SlotRequest, now: Date, held: Bool) -> Double {
        let kind = stats.kinds[Int(request.kind.rawValue)]
        var p = kind.probability(request.probability)
        let load = loadTime(request)
        var saved = kind.expectedSaved(load: load, after: 0)
        if held {
            let age = max(0, now.timeIntervalSince(request.lastNeeded))
            let survival = kind.survival(after: age)
            p = p * survival / max(1e-6, 1 - p * (1 - survival))
            saved = kind.expectedSaved(load: load, after: age)
        }
        return p * saved - cost(of: request, now: now)
    }

    func cost(of request: SlotRequest, now: Date) -> Double {
        var cost = request.kind == .woken ? costs.woken : costs.page
        if request.isSearch {
            let recent = starts.lazy.filter { $0.search && now.timeIntervalSince($0.time) < 60 }.count
            cost += costs.search * (1 + Double(recent) / 10)
        }
        return cost
    }

    // MARK: Replay

    struct ReplayResult: Sendable, CustomStringConvertible {
        var loads = 0, used = 0, saved = 0.0, cost = 0.0
        var value: Double { saved - cost }
        var wasted: Int { loads - used }
        var savedPerLoad: Double { loads == 0 ? 0 : saved / Double(loads) }
        var description: String {
            String(format: "loads %d, used %d, wasted %d, saved %.1f s (%.0f ms per load), value %.1f s",
                   loads, used, wasted, saved, 1000 * savedPerLoad, value)
        }
    }

    /// Replays the logged arrivals and outcomes through a fresh policy in `mode` (learning online
    /// from what it holds, as it would live). A logged request the replayed policy did not hold
    /// at its outcome saves nothing.
    static func replay(_ log: [SlotStats.Event], limits: Limits, costs: Costs, mode: Mode) -> ReplayResult {
        var policy = SlotPolicy(limits: limits, mode: mode)
        policy.costs = costs
        var held: [Int: SlotRequest] = [:]
        var loads: [Int: Double] = [:]
        var result = ReplayResult()
        for event in log {
            let now = Date(timeIntervalSinceReferenceDate: event.time)
            switch event.kind {
            case .arrival:
                guard let stored = event.request else { continue }
                let request = SlotRequest(id: event.id, kind: stored.kind, hostKey: UInt64(bitPattern: stored.hostKey),
                                          probability: stored.probability, isSearch: stored.isSearch, isPress: stored.isPress,
                                          started: Date(timeIntervalSinceReferenceDate: stored.started))
                if let load = event.load { policy.stats.noteLoad(hostKey: request.hostKey, kind: request.kind, seconds: load) }
                let decision = policy.admit(request, held: Array(held.values), now: now)
                switch decision {
                case .reject: continue
                case .admit: break
                case .admitEvicting(let ids):
                    for id in ids { held[id] = nil; policy.dropped(id, reason: .evicted, now: now) }
                }
                held[request.id] = request
                loads[request.id] = event.load
                result.loads += 1
                result.cost += policy.cost(of: request, now: now)
            case .outcome:
                guard let request = held.removeValue(forKey: event.id) else { continue }
                switch event.used {
                case true?:
                    let lead = now.timeIntervalSince(request.started)
                    result.used += 1
                    result.saved += min(loads[event.id] ?? policy.loadTime(request), max(0, lead))
                    policy.used(event.id, now: now)
                case false?:
                    policy.dropped(event.id, reason: .unused, now: now)
                case nil:
                    policy.dropped(event.id, reason: .evicted, now: now)
                }
            }
        }
        return result
    }
}

/// What the allocator learned (hashed keys only), persisted by `SlotAllocator`.
struct SlotStats: Codable, Sendable {
    /// Lead time (start → used) bins, upper edges in seconds; the last is open.
    static let leadEdges: [Double] = [0.25, 0.5, 1, 2, 4, 8, 16, 32, .infinity]
    static let leadMids: [Double] = [0.15, 0.4, 0.75, 1.5, 3, 6, 12, 24, 45]

    struct Kind: Codable, Sendable {
        /// Beta prior (mean, strength) and counts of uncensored outcomes.
        var headStart: Double?
        var priorMean: Double
        var priorStrength: Double = 10
        var used = 0.0, unused = 0.0   // of requests without a probability of their own
        var leadCounts: [Double]
        /// Recent (logit of the source's probability, used) pairs, and the Platt fit on them.
        var scores: [Float] = []
        var labels: [Bool] = []
        var plattA: Float = 1, plattB: Float = 0
        var sinceFit = 0
        /// Load time when no host has one (EWMA of this kind's measured loads).
        var load: Double

        init(prior: Double, typicalLead: Double, load: Double) {
            priorMean = prior
            self.load = load
            leadCounts = [Double](repeating: 0.1, count: SlotStats.leadEdges.count)
            let bin = SlotStats.leadEdges.firstIndex { typicalLead <= $0 } ?? 0
            leadCounts[bin] += 3
        }

        static let minFit = 30
        mutating func fit() {
            (plattA, plattB) = Trainer.platt(scores: scores, labels: labels, prior: 2)   // a few dozen outcomes outweigh it
            if plattA < 0 {   // "surer is worse" is noise, never a rule: everything gets the overall rate
                let rate = (Double(labels.lazy.filter { $0 }.count) + 1) / Double(labels.count + 2)
                (plattA, plattB) = (0, Float(Foundation.log(rate / (1 - rate))))
            }
            sinceFit = 0
        }

        var baseRate: Double { (used + priorMean * priorStrength) / (used + unused + priorStrength) }

        /// P(used): the source's probability through this kind's Platt fit, else the base rate.
        func probability(_ given: Float?) -> Double {
            guard let given else { return baseRate }
            if plattA == 1, plattB == 0 { return Double(given) }   // nothing learned yet
            let p = min(max(Double(given), 1e-4), 1 - 1e-4)
            let z = Double(plattA) * Foundation.log(p / (1 - p)) + Double(plattB)
            return 1 / (1 + exp(-z))
        }

        /// P(lead > age | used).
        func survival(after age: Double) -> Double {
            let total = leadCounts.reduce(0, +)
            var remaining = 0.0
            for (i, count) in leadCounts.enumerated() where SlotStats.leadMids[i] > age { remaining += count }
            return max(0.02, remaining / total)
        }

        /// E[min(load, lead) | used, lead > after] (lead from the start; a held page saves its whole
        /// load time when used, however long it has been held).
        func expectedSaved(load: Double, after: Double) -> Double {
            var total = 0.0, saved = 0.0
            for (i, count) in leadCounts.enumerated() where SlotStats.leadMids[i] > after {
                total += count
                saved += count * min(load, SlotStats.leadMids[i])
            }
            return total > 0 ? saved / total : 0
        }
    }

    var kinds: [Kind] = SlotKind.allCases.map { kind in
        switch kind {
        case .bar: return Kind(prior: 0.5, typicalLead: 1, load: 1)
        case .newTab: return Kind(prior: 0.3, typicalLead: 3, load: 1)
        case .hover: return Kind(prior: 0.4, typicalLead: 0.5, load: 1)
        case .press: return Kind(prior: 0.85, typicalLead: 0.2, load: 1)
        case .result: return Kind(prior: 0.3, typicalLead: 2, load: 0.8)
        case .next: return Kind(prior: 0.3, typicalLead: 15, load: 1)
        case .predicted: return Kind(prior: 0.25, typicalLead: 4, load: 1)
        case .woken: return Kind(prior: 0.5, typicalLead: 0.7, load: 1.5)
        case .barSearch: return Kind(prior: 0.5, typicalLead: 1, load: 1)
        }
    }

    /// EWMA (α 0.3) of measured load times per host key, at most 2,000 hosts.
    var hostLoads: [Int64: Double] = [:]
    var outcomes = 0
    var mode: SlotPolicy.Mode = .fixed
    /// Value of the last replay check (seconds).
    var replayFixed = 0.0, replayLearned = 0.0
    var replayRanked: Double?

    /// A file from before `barSearch` (Dec 18) has one kind fewer: search guesses start from what
    /// the bar learned for both, until their own outcomes take over. Anything else as it is.
    static func upgraded(_ stats: SlotStats?) -> SlotStats? {
        guard var older = stats, older.kinds.count == SlotKind.allCases.count - 1,
              Int(SlotKind.barSearch.rawValue) == older.kinds.count else { return stats }
        older.kinds.append(older.kinds[Int(SlotKind.bar.rawValue)])
        return older
    }

    /// What the outcomes were collected under. A change of the triggers makes earlier ones say
    /// nothing about the new ones: 1 = the 50 ms hover delay and the prediction that survives
    /// the pointer reaching its link. 2 = a click that opened its link itself, because Kite was late or could not
    /// hand the page over, no longer counts as the site handling its own clicks: the clicks start over.
    static let currentRules = 2
    var rules: Int?

    mutating func migrate() {
        let before = rules ?? 0
        guard before < Self.currentRules else { return }
        rules = Self.currentRules
        clicks = nil
        guard before < 1 else { return }
        let fresh = SlotStats().kinds
        for kind in [SlotKind.hover, .predicted, .woken, .next] {
            let i = Int(kind.rawValue)
            let (load, headStart) = (kinds[i].load, kinds[i].headStart)
            kinds[i] = fresh[i]
            kinds[i].load = load
            kinds[i].headStart = headStart
        }
        for i in kinds.indices where kinds[i].scores.count >= Kind.minFit { kinds[i].fit() }   // the fit of before could diverge
    }

    /// Per site: pressed links whose page the click took over, and those the site's own script handled.
    struct Clicks: Codable, Sendable { var taken = 0.0, missed = 0.0 }
    var clicks: [Int64: Clicks]?

    mutating func noteClick(host: Int64, taken: Bool) {
        var all = clicks ?? [:]
        if all[host] == nil, all.count >= 1_000 { all.removeAll() }
        var item = all[host] ?? Clicks()
        if taken { item.taken += 1 } else { item.missed += 1 }
        if item.taken + item.missed > 20 { item.taken /= 2; item.missed /= 2 }   // recent clicks count more
        all[host] = item
        clicks = all
    }

    /// At least 4 pressed links, fewer than 1 in 4 taken over.
    func handlesClicks(_ host: UInt64) -> Bool {
        guard let item = clicks?[Int64(bitPattern: host)] else { return false }
        return item.taken + item.missed >= 4 && item.taken < 0.25 * (item.taken + item.missed)
    }

    // MARK: Event log (for the replay), the newest 3,000 events

    struct Event: Codable, Sendable {
        enum Kind: UInt8, Codable, Sendable { case arrival, outcome }
        var kind: Kind
        var id: Int
        var time: TimeInterval
        var request: StoredRequest?
        var load: Double?
        var used: Bool?
    }

    /// A request in the log (Codable; dates as seconds since 2001).
    struct StoredRequest: Codable, Sendable {
        var kind: SlotKind
        /// The host key's bit pattern (property lists keep signed integers).
        var hostKey: Int64
        var probability: Float?
        var isSearch: Bool
        var isPress: Bool
        var started: TimeInterval
    }

    var log: [Event] = []
    static let logLimit = 3_000

    mutating func logArrival(_ request: SlotRequest, load: Double, now: Date) {
        append(Event(kind: .arrival, id: request.id, time: now.timeIntervalSinceReferenceDate,
                     request: StoredRequest(kind: request.kind, hostKey: Int64(bitPattern: request.hostKey), probability: request.probability,
                                            isSearch: request.isSearch, isPress: request.isPress,
                                            started: request.started.timeIntervalSinceReferenceDate),
                     load: load))
    }

    mutating func logOutcome(id: Int, used: Bool?, now: Date) {
        append(Event(kind: .outcome, id: id, time: now.timeIntervalSinceReferenceDate, used: used))
    }

    private mutating func append(_ event: Event) {
        log.append(event)
        if log.count > Self.logLimit + 500 { log.removeFirst(log.count - Self.logLimit) }
    }

    mutating func learn(_ request: SlotRequest, used: Bool, lead: Double, now: Date) {
        outcomes += 1
        logOutcome(id: request.id, used: used, now: now)
        var kind = kinds[Int(request.kind.rawValue)]
        if request.ownLink, used || request.isPress { noteClick(host: Int64(bitPattern: request.hostKey), taken: used) }
        if request.probability == nil { if used { kind.used += 1 } else { kind.unused += 1 } }
        if used {
            let bin = Self.leadEdges.firstIndex { max(0, lead) <= $0 } ?? Self.leadEdges.count - 1
            kind.leadCounts[bin] += 1
        }
        if let p = request.probability {
            let clamped = min(max(Double(p), 1e-4), 1 - 1e-4)
            kind.scores.append(Float(Foundation.log(clamped / (1 - clamped))))
            kind.labels.append(used)
            if kind.scores.count > 400 { kind.scores.removeFirst(); kind.labels.removeFirst() }
            kind.sinceFit += 1
            if kind.sinceFit >= 20, kind.scores.count >= Kind.minFit { kind.fit() }
        }
        kinds[Int(request.kind.rawValue)] = kind
    }

    mutating func noteLoad(hostKey: UInt64, kind: SlotKind?, seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        let value = min(seconds, 30)
        if hostKey != 0 {
            let key = Int64(bitPattern: hostKey)
            if hostLoads[key] == nil, hostLoads.count >= 2_000 { hostLoads.removeAll() }
            hostLoads[key] = hostLoads[key].map { 0.7 * $0 + 0.3 * value } ?? value
        }
        if let kind { kinds[Int(kind.rawValue)].load = 0.9 * kinds[Int(kind.rawValue)].load + 0.1 * value }
    }

    func loadTime(hostKey: UInt64, kind: SlotKind) -> Double {
        hostLoads[Int64(bitPattern: hostKey)] ?? kinds[Int(kind.rawValue)].load
    }
}

/// The slot allocator on the main actor (docs/predict-nets/slots.md): the Preloader asks it
/// before starting anything (`admit`), when it needs room (`evictionOrder`), and tells it what
/// became of each preload (`used`, `dropped`) and how long pages took (`noteLoadTime`).
///
/// Every 10 outcomes the log is replayed through all three policies (`replayRanked` and the others
/// in the stats): diagnostic unless the comparison switch is on.
/// Statistics in `Predict.directory/slots.stats` use salted host keys. `Predict.forget()`
/// removes them.
@MainActor
final class SlotAllocator {
    private static var instance: SlotAllocator?
    /// Made at the Preloader's first use (Performance only): until then nothing exists.
    static var shared: SlotAllocator {
        if let instance { return instance }
        let made = SlotAllocator()
        instance = made
        return made
    }

    /// Quit (Predict.flush): writes pending stats if the allocator exists.
    static func flushForQuit() { instance?.flush() }

    private(set) var policy: SlotPolicy
    var forcedMode: SlotPolicy.Mode? { didSet { if let forcedMode { policy.mode = forcedMode } } }
    var mode: SlotPolicy.Mode { policy.mode }

    /// The learned policy leads as soon as replaying the user's own logged requests says it is
    /// better than the fixed rules: no minimum count, no margin (the owner's rule, Dec 11; it was
    /// 200 outcomes, every 50, and 2 % better).
    static let minOutcomes = 1
    static let checkEvery = 10
    /// Stats are written this long after a change (the file holds the replay log: ~140 KB).
    static let writeDelay: TimeInterval = 30

    private let fileURL: URL
    private let queue = DispatchQueue(label: "kite.predict.slots", qos: .utility)
    private var loaded = false, loading = false
    private var dirty = false
    private var writeScheduled = false
    private var checking = false
    private var outcomesAtCheck = 0
    private var token = 0
    /// Per-run salt for host keys asked before the journal's salt is read (never persisted:
    /// load times keyed with it are not recorded).
    private let runSalt = UInt64.random(in: .min ... .max)

    private init() {
        fileURL = Predict.directory.appendingPathComponent("slots.stats")
        policy = SlotPolicy(limits: .forMemory(ProcessInfo.processInfo.physicalMemory), mode: Predict.slotLearningEnabled ? .fixed : .ranked)
        policy.stats.rules = SlotStats.currentRules
        Predict.onForget { SlotAllocator.shared.forget() }
    }

    /// The salted key of a URL's bare host.
    func hostKey(_ url: URL) -> UInt64 {
        PredictHash.hostKey(url, salt: NavJournal.shared.salt ?? runSalt)
    }

    var limits: SlotPolicy.Limits {
        get { policy.limits }
        set { policy.limits = newValue }
    }

    // MARK: API for the Preloader

    func admit(_ request: SlotRequest, held: [SlotRequest], now: Date = Date()) -> SlotAdmission {
        ensureLoaded()
        let decision = policy.admit(request, held: held, now: now)
        if case .reject = decision { return decision }
        changed()
        return decision
    }

    func evictionOrder(_ held: [SlotRequest], now: Date = Date()) -> [Int] {
        policy.evictionOrder(held, now: now)
    }

    func used(_ id: Int, headStart: Double? = nil, now: Date = Date()) {
        if let seconds = headStart, seconds.isFinite, seconds > 0, let request = policy.live[id] {
            let i = Int(request.kind.rawValue)
            let previous = policy.stats.kinds[i].headStart
            let observed = min(seconds, 30)
            policy.stats.kinds[i].headStart = previous.map { 0.8 * $0 + 0.2 * observed } ?? observed
        }
        policy.used(id, now: now)
        changed()
        considerCheck()
    }

    func pressed(_ id: Int) { policy.pressed(id) }

    func dropped(_ id: Int, reason: SlotDropReason, now: Date = Date()) {
        policy.dropped(id, reason: reason, now: now)
        changed()
        considerCheck()
    }

    /// A page finished loading (hidden or not) after `seconds`.
    func noteLoadTime(url: URL, seconds: Double, kind: SlotKind? = nil) {
        guard NavJournal.enabled, let salt = NavJournal.shared.salt else { return }
        policy.noteLoadTime(hostKey: PredictHash.hostKey(url, salt: salt), kind: kind, seconds: seconds)
        changed()
    }

    // MARK: Mode

    private func considerCheck() {
        let outcomes = policy.stats.outcomes
        guard Predict.slotLearningEnabled, forcedMode == nil, !checking, outcomes >= Self.minOutcomes,
              outcomes - outcomesAtCheck >= Self.checkEvery else { return }
        guard Predict.mayTrain else { Predict.afterLowPower("slots") { SlotAllocator.instance?.considerCheck() }; return }
        checking = true
        outcomesAtCheck = outcomes
        let log = policy.stats.log, limits = policy.limits, costs = policy.costs
        let token = token
        queue.async {
            let fixed = SlotPolicy.replay(log, limits: limits, costs: costs, mode: .fixed)
            let learned = SlotPolicy.replay(log, limits: limits, costs: costs, mode: .learned)
            let ranked = SlotPolicy.replay(log, limits: limits, costs: costs, mode: .ranked)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let allocator = SlotAllocator.shared
                    allocator.checking = false
                    guard allocator.token == token, allocator.forcedMode == nil else { return }
                    allocator.policy.stats.replayFixed = fixed.value
                    allocator.policy.stats.replayLearned = learned.value
                    allocator.policy.stats.replayRanked = ranked.value
                    let wins = learned.value > 0 && learned.value > fixed.value
                    // The verdict is kept either way; it takes charge only while the switch is on.
                    allocator.policy.stats.mode = wins ? .learned : .fixed
                    allocator.policy.mode = Predict.slotLearningEnabled ? allocator.policy.stats.mode : .ranked
                    allocator.changed()
                    allocator.considerCheck()   // outcomes that came in meanwhile
                }
            }
        }
    }

    // MARK: Files

    private func ensureLoaded() {
        guard !loaded, !loading, NavJournal.enabled else { return }
        loading = true
        NavJournal.shared.prepare()
        let url = fileURL, token = token
        let asked = NavJournal.shared.generation
        let journal = NavJournal.shared
        queue.async {
            var stats: SlotStats?
            journal.whenCurrent(asked) {
                stats = (try? Data(contentsOf: url)).flatMap { try? PropertyListDecoder().decode(SlotStats.self, from: $0) }
                stats = SlotStats.upgraded(stats)
                // Arrays are indexed by kind and lead bin: a file of another build (more or fewer
                // kinds) or a damaged one would index out of range. Such a file starts anew.
                if let loaded = stats, loaded.kinds.count != SlotKind.allCases.count
                    || loaded.kinds.contains(where: { $0.leadCounts.count != SlotStats.leadEdges.count || $0.scores.count != $0.labels.count }) {
                    stats = nil
                }
            }
            let loadedStats = stats
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let allocator = SlotAllocator.shared
                    guard allocator.token == token else { return }
                    allocator.loading = false
                    allocator.loaded = true
                    if let loadedStats {
                        // Outcomes that came in while reading are kept on top of the file's.
                        let fresh = allocator.policy.stats
                        allocator.policy.stats = loadedStats
                        allocator.policy.stats.migrate()
                        allocator.policy.stats.log += fresh.log
                        if allocator.forcedMode == nil {
                            allocator.policy.mode = Predict.slotLearningEnabled ? loadedStats.mode : .ranked
                        }
                    }
                }
            }
        }
    }

    private func changed() {
        guard NavJournal.enabled else { return }
        dirty = true
        guard !writeScheduled else { return }
        writeScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.writeDelay) {
            MainActor.assumeIsolated { SlotAllocator.shared.write() }
        }
    }

    private func write() {
        writeScheduled = false
        guard dirty, loaded, NavJournal.enabled else { return }
        dirty = false
        let stats = policy.stats, url = fileURL
        let asked = NavJournal.shared.generation
        let journal = NavJournal.shared
        queue.async {
            journal.whenCurrent(asked) {
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                if let data = try? encoder.encode(stats) { try? data.write(to: url, options: .atomic) }
            }
        }
    }

    /// Quit: writes pending stats now.
    func flush() {
        if dirty { write() }
        queue.sync {}
    }

    private func forget() {
        token += 1
        let limits = policy.limits
        policy = SlotPolicy(limits: limits, mode: forcedMode ?? (Predict.slotLearningEnabled ? .fixed : .ranked))
        policy.stats.rules = SlotStats.currentRules
        loaded = false
        loading = false
        dirty = false
        outcomesAtCheck = 0
    }

    #if DEBUG
    func resetRatesForTesting() { policy.clearStarts() }
    /// Forgets what `kind`'s outcomes taught (self-tests whose earlier checks left it unused).
    func resetOutcomesForTesting(_ kind: SlotKind) {
        policy.stats.kinds[Int(kind.rawValue)] = SlotStats().kinds[Int(kind.rawValue)]
    }
    func flushForTesting() { write(); queue.sync {} }
    var fileURLForTesting: URL { fileURL }
    var loadedForTesting: Bool { loaded }
    #endif
}
