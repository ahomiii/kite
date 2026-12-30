import Foundation

/// Net D, "next site" (docs/predict-nets/netd.md): the pure part. Features, the class
/// vocabulary, sample rows from the journal, the two baselines, prequential scores and the
/// training step. No shared state: everything runs on the journal's utility queue.
///
/// Shape **114 → 32 → 49** (ReLU, softmax): 5,297 parameters, 21 KB.
/// Classes: the user's top 48 hosts (salted keys, chosen from the journal by recency-weighted
/// frequency, kept in their slots across trainings) and "other".
enum NextSiteModel {
    static let schemaVersion: UInt32 = 1
    static let hostClasses = 48
    static let classes = hostClasses + 1
    static var other: Int { hostClasses }
    static let hidden = 32

    /// Inputs (schema version 1).
    enum Input {
        /// sin, cos of 2π·hour/24; sin, cos of 4π·hour/24 (two peaks a day).
        static let time = 0
        static let weekend = 4
        /// Monday … Sunday, one-hot.
        static let weekday = 5
        /// How the navigation starts: new tab page, typed in the bar, other (bookmark).
        static let context = 12
        /// log1p(minutes since the last navigation) / log1p(1440), clamped.
        static let gap = 15
        /// The last host's class, one-hot (none: all 0).
        static let last = 16
        /// The host before it, one-hot.
        static let last2 = 16 + classes
        static let count = 16 + 2 * classes
    }

    static var sizes: [Int] { [Input.count, hidden, classes] }
    /// Target columns: class index, recency weight.
    static let targetWidth = 2

    enum Context: Int, Sendable { case newTab = 0, typed = 1, other = 2 }

    /// What a journal record teaches: only navigations the user started toward a site of their
    /// choosing (typed, new tab page, bookmark). A typed navigation from an empty tab counts as
    /// "new tab" (the new tab page was showing).
    static func context(of record: NavRecord) -> Context? {
        switch record.how {
        case .newTab: return .newTab
        case .typed: return record.previousHost == 0 ? .newTab : .typed
        case .bookmark: return record.previousHost == 0 ? .newTab : .other
        default: return nil
        }
    }

    // MARK: Vocabulary

    struct Vocabulary: Sendable, Equatable {
        /// `hostClasses` slots; 0 = empty.
        private(set) var hosts: [UInt64]
        private var index: [UInt64: Int]

        init(hosts: [UInt64]) {
            var slots = Array(hosts.prefix(NextSiteModel.hostClasses))
            slots += [UInt64](repeating: 0, count: NextSiteModel.hostClasses - slots.count)
            self.hosts = slots
            var index: [UInt64: Int] = [:]
            for (i, host) in slots.enumerated() where host != 0 { index[host] = i }
            self.index = index
        }

        /// The class of a host: its slot, or "other".
        func classOf(_ host: UInt64) -> Int { index[host] ?? NextSiteModel.other }
        func contains(_ host: UInt64) -> Bool { index[host] != nil }
        var filled: Int { index.count }

        /// 20-bit checksum tying a saved net to its vocabulary file.
        var check: Float {
            var hash: UInt64 = 0xCBF2_9CE4_8422_2325
            for host in hosts { hash = (hash ^ host) &* 0x0000_0100_0000_01B3 }
            return Float((hash ^ (hash >> 32)) & 0xF_FFFF)
        }

        func encoded() -> Data {
            var data = Data()
            func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
            put(UInt32(0x4456_544B))   // "KTVD"
            put(UInt32(hosts.count))
            for host in hosts { put(host) }
            put(data.withUnsafeBytes { TinyNet.checksum($0) })
            return data
        }

        static func decode(_ data: Data) -> Vocabulary? {
            guard data.count == 8 + 8 * NextSiteModel.hostClasses + 4 else { return nil }
            return data.withUnsafeBytes { bytes -> Vocabulary? in
                func u32(_ at: Int) -> UInt32 { UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }
                let end = bytes.count - 4
                guard u32(0) == 0x4456_544B, Int(u32(4)) == NextSiteModel.hostClasses,
                      u32(end) == TinyNet.checksum(UnsafeRawBufferPointer(rebasing: bytes[0..<end])) else { return nil }
                let hosts = (0..<NextSiteModel.hostClasses).map {
                    UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 8 + 8 * $0, as: UInt64.self))
                }
                return Vocabulary(hosts: hosts)
            }
        }
    }

    /// Half-life of a navigation's weight in the vocabulary choice and the training rows.
    static let halfLifeDays: Double = 30

    /// The top hosts by recency-weighted frequency (a target navigation weighs 1, any other
    /// record 0.25, halved every 30 days). Stable: a host of `previous` keeps its slot while it is
    /// still among the top 2 × 48; freed slots take the best new hosts.
    static func chooseVocabulary(_ records: [NavRecord], previous: Vocabulary?, now: TimeInterval) -> Vocabulary {
        var score: [UInt64: Double] = [:]
        for record in records where record.host != 0 {
            let weight = context(of: record) != nil ? 1.0 : 0.25
            score[record.host, default: 0] += weight * exp2(-max(0, now - record.time) / 86_400 / halfLifeDays)
        }
        let ranked = score.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
        guard let previous else { return Vocabulary(hosts: ranked) }
        let keep = Set(ranked.prefix(2 * hostClasses))
        var slots = previous.hosts.map { keep.contains($0) ? $0 : 0 }
        let taken = Set(slots)
        var fresh = ranked.filter { !taken.contains($0) }.makeIterator()
        for i in slots.indices where slots[i] == 0 {
            guard let host = fresh.next() else { break }
            slots[i] = host
        }
        return Vocabulary(hosts: slots)
    }

    // MARK: Features

    /// Local calendar values of a local time (seconds since 2001-01-01, a Monday).
    static func hour(_ localTime: TimeInterval) -> Double {
        let day = localTime.truncatingRemainder(dividingBy: 86_400)
        return (day < 0 ? day + 86_400 : day) / 3_600
    }

    static func weekday(_ localTime: TimeInterval) -> Int {
        let days = Int((localTime / 86_400).rounded(.down))
        return ((days % 7) + 7) % 7   // 0 Monday … 6 Sunday
    }

    /// Writes one row of `Input.count` features.
    static func features(localTime: TimeInterval, context: Context, gap: TimeInterval?, last: Int?, last2: Int?,
                         into row: UnsafeMutablePointer<Float>) {
        row.update(repeating: 0, count: Input.count)
        let angle = 2 * Double.pi * hour(localTime) / 24
        row[Input.time] = Float(sin(angle))
        row[Input.time + 1] = Float(cos(angle))
        row[Input.time + 2] = Float(sin(2 * angle))
        row[Input.time + 3] = Float(cos(2 * angle))
        let day = weekday(localTime)
        row[Input.weekend] = day >= 5 ? 1 : 0
        row[Input.weekday + day] = 1
        row[Input.context + context.rawValue] = 1
        let minutes = max(0, (gap ?? 86_400) / 60)
        row[Input.gap] = Float(min(1, log1p(minutes) / log1p(1_440)))
        if let last { row[Input.last + last] = 1 }
        if let last2 { row[Input.last2 + last2] = 1 }
    }

    // MARK: Rows

    /// A target navigation and its context, for the baselines and scores.
    struct Event: Sendable {
        var time: TimeInterval
        var localTime: TimeInterval
        var host: UInt64
        var context: Context
        var gap: TimeInterval?
        var last: UInt64
        var last2: UInt64
    }

    /// Walks the journal in time order: the target navigations with what preceded them (the last
    /// two distinct hosts the user was on, any record kind).
    static func events(_ records: [NavRecord]) -> [Event] {
        var events: [Event] = []
        var last: UInt64?, last2: UInt64 = 0
        var lastTime: TimeInterval?
        for record in records {
            if let context = context(of: record) {
                events.append(Event(time: record.time, localTime: record.localTime, host: record.host, context: context,
                                    gap: lastTime.map { record.time - $0 }, last: last ?? 0, last2: last2))
            }
            if last != record.host {
                last2 = last ?? 0
                last = record.host
            }
            lastTime = record.time
        }
        return events
    }

    static func samples(_ history: [Event], vocab: Vocabulary, limit: Int = .max) -> Trainer.Samples {
        let events = history.suffix(limit)
        let width = Input.count + targetWidth
        var values = [Float](repeating: 0, count: events.count * width)
        let newest = events.last?.time ?? 0
        values.withUnsafeMutableBufferPointer { buffer in
            for (i, event) in events.enumerated() {
                let row = buffer.baseAddress! + i * width
                features(event, vocab: vocab, into: row)
                row[Input.count] = Float(vocab.classOf(event.host))
                row[Input.count + 1] = Float(max(0.1, exp2(-(newest - event.time) / 86_400 / halfLifeDays)))
            }
        }
        return Trainer.Samples(values: values, rows: events.count, inputWidth: Input.count, targetWidth: targetWidth)
    }

    static func features(_ event: Event, vocab: Vocabulary, into row: UnsafeMutablePointer<Float>) {
        features(localTime: event.localTime, context: event.context, gap: event.gap,
                 last: event.last == 0 ? nil : vocab.classOf(event.last),
                 last2: event.last2 == 0 ? nil : vocab.classOf(event.last2), into: row)
    }

    // MARK: Probabilities

    /// Softmax of the logits divided by the temperature, in place.
    static func softmax(_ logits: UnsafeMutablePointer<Float>, temperature: Float) {
        var top = -Float.infinity
        for i in 0..<classes { top = max(top, logits[i]) }
        var sum: Float = 0
        for i in 0..<classes {
            logits[i] = exp((logits[i] - top) / temperature)
            sum += logits[i]
        }
        for i in 0..<classes { logits[i] /= sum }
    }

    /// Temperature that minimises the mean log loss of `logits` (rows × classes) against
    /// `labels` (golden section on log T in [-1.2, 1.6]: T 0.3 … 5).
    static func temperature(logits: [Float], labels: [Int]) -> Float {
        guard !labels.isEmpty else { return 1 }
        func loss(_ t: Double) -> Double {
            var total = 0.0
            for (row, label) in labels.enumerated() {
                var top = -Float.infinity
                for c in 0..<classes { top = max(top, logits[row * classes + c]) }
                var sum = 0.0
                for c in 0..<classes { sum += exp(Double(logits[row * classes + c] - top) / t) }
                total += log(sum) - Double(logits[row * classes + label] - top) / t
            }
            return total / Double(labels.count)
        }
        var a = -1.2, b = 1.6
        let g = (sqrt(5.0) - 1) / 2
        var c = b - g * (b - a), d = a + g * (b - a)
        for _ in 0..<40 {
            if loss(exp(c)) < loss(exp(d)) { b = d } else { a = c }
            c = b - g * (b - a); d = a + g * (b - a)
        }
        return Float(exp((a + b) / 2))
    }

    // MARK: Baselines

    /// The two baselines, fed target navigations in time order, each asked before it learns the
    /// next one (prequential by construction):
    /// - time of day (NewTabPredictor's scorer, docs/predictive-preload.md): over the last 400
    ///   openings, Σ exp(−d²/2σ²), d the distance in hours on the clock, σ 1.5 h, plus 0.05 per
    ///   opening;
    /// - plain frequency over the same 400.
    struct Baselines {
        static let window = 400
        private var ring: [(host: UInt64, hour: Double)] = []
        private var next = 0
        /// Distinct hosts seen in all events so far (log-loss smoothing).
        private var seen = Set<UInt64>()

        mutating func learn(_ event: Event) {
            let item = (event.host, NextSiteModel.hour(event.localTime))
            if ring.count < Self.window { ring.append(item) } else { ring[next] = item; next = (next + 1) % Self.window }
            seen.insert(event.host)
        }

        /// (time-of-day scores, frequency counts) per host.
        func scores(at localTime: TimeInterval) -> (timeOfDay: [UInt64: Double], frequency: [UInt64: Double]) {
            let hour = NextSiteModel.hour(localTime)
            var tod: [UInt64: Double] = [:], freq: [UInt64: Double] = [:]
            for (host, h) in ring {
                var d = abs(h - hour)
                d = min(d, 24 - d)
                tod[host, default: 0] += exp(-d * d / (2 * 1.5 * 1.5)) + 0.05
                freq[host, default: 0] += 1
            }
            return (tod, freq)
        }

        /// The probability a smoothed score table gives `host` (add-0.5 over the seen hosts + one unseen).
        func probability(of host: UInt64, in table: [UInt64: Double]) -> Double {
            let total = table.values.reduce(0, +)
            let k = Double(seen.count + 1)
            return ((table[host] ?? 0) + 0.5) / (total + 0.5 * k)
        }
    }

    /// Top-k hosts of a table, best first (ties: smaller key, deterministic).
    static func top(_ table: [UInt64: Double], _ k: Int) -> [UInt64] {
        Array(table.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(k).map(\.key))
    }

    // MARK: Scores

    /// How often the net's and the rule's first picks were right when the net was about this sure.
    /// Each new navigation in the bin first shrinks what is there by `decay`, so the bin follows
    /// the net as it learns (half the weight is on the last 34 navigations of the bin).
    struct Bin: Sendable, Equatable {
        static let decay = 0.98
        var n = 0.0, net = 0.0, rule = 0.0

        /// Adds later navigations. `later.n` sums 1 + decay + decay² + …, which gives back how much
        /// they shrink what came before them: adding one by one or all at once is the same.
        mutating func add(_ later: Bin) {
            let keep = max(0, 1 - later.n * (1 - Self.decay))
            n = n * keep + later.n
            net = net * keep + later.net
            rule = rule * keep + later.rule
        }
    }

    struct Score: Sendable, Equatable {
        /// Lower edges of bins 1…4 over the net's calibrated top-1 probability (bin 0 starts at
        /// 0). 0.2 and 0.5 are where a guess may do more (`PreloadTier`); the others split the
        /// ranges above them.
        static let binEdges: [Float] = [0.2, 0.35, 0.5, 0.75]
        static func bin(of p: Float) -> Int { binEdges.filter { p >= $0 }.count }

        var n = 0
        var net1 = 0, net3 = 0, tod1 = 0, tod3 = 0, freq1 = 0, freq3 = 0
        var netLogLoss = 0.0, todLogLoss = 0.0
        /// The rule here is time of day, the stand-in for NewTabPredictor's own scorer.
        var bins = [Bin](repeating: Bin(), count: binEdges.count + 1)

        mutating func add(_ other: Score) {
            n += other.n
            net1 += other.net1; net3 += other.net3
            tod1 += other.tod1; tod3 += other.tod3
            freq1 += other.freq1; freq3 += other.freq3
            netLogLoss += other.netLogLoss; todLogLoss += other.todLogLoss
            for i in bins.indices { bins[i].add(other.bins[i]) }
        }

        /// One navigation: how sure the net was of its first pick, and which first picks were right.
        mutating func addToBin(p: Float, netRight: Bool, ruleRight: Bool) {
            bins[Self.bin(of: p)].add(Bin(n: 1, net: netRight ? 1 : 0, rule: ruleRight ? 1 : 0))
        }

        func rate(_ hits: Int) -> Double { n == 0 ? 0 : Double(hits) / Double(n) }

        /// Net D acts once, on the user's navigations it had not seen, its top-1 beats both
        /// baselines', or equals the better one while its log loss is below time of day's, and its
        /// top-3 is within 2 points of theirs. No minimum count (the owner's rule, Dec 11; it was
        /// 100 navigations).
        var netEarned: Bool {
            let rule1 = max(tod1, freq1)
            return n > 0 && (net1 > rule1 || (net1 == rule1 && netLogLoss < todLogLoss))
                && rate(net3) >= max(rate(tod3), rate(freq3)) - 0.02
        }

        /// With the gate open: whether the net's first pick, of probability `p`, is used rather than
        /// the rule's. An empty bin (0 ≥ 0) follows the gate: the net's.
        func netLeads(at p: Float) -> Bool {
            let bin = bins[Self.bin(of: p)]
            return bin.net >= bin.rule
        }

        var summary: String {
            func pct(_ hits: Int) -> String { String(format: "%.1f%%", 100 * rate(hits)) }
            return "n \(n): net top-1 \(pct(net1)) top-3 \(pct(net3)); time-of-day top-1 \(pct(tod1)) top-3 \(pct(tod3)); "
                + "frequency top-1 \(pct(freq1)) top-3 \(pct(freq3)); log loss net "
                + String(format: "%.3f", n == 0 ? 0 : netLogLoss / Double(n)) + " vs time-of-day "
                + String(format: "%.3f", n == 0 ? 0 : todLogLoss / Double(n))
        }

        /// "0.20+: 12.0 net 7.1 rule 5.3" per bin (decayed counts).
        var binSummary: String {
            zip([0] + Self.binEdges, bins).map { edge, bin in
                String(format: "%.2f+: %.1f net %.1f rule %.1f", edge, bin.n, bin.net, bin.rule)
            }.joined(separator: "; ")
        }

        static let extrasKeys = ["preqN", "preqNet1", "preqNet3", "preqTod1", "preqTod3", "preqFreq1", "preqFreq3", "preqNetLL", "preqTodLL"]

        /// 9 + 3 × 5 keys, always all of them, so a merge never leaves an older value. With the
        /// net's other extras that stays below TinyNet's limit of 64 (the self-test checks).
        var extras: [String: Float] {
            let values = [Double(n), Double(net1), Double(net3), Double(tod1), Double(tod3), Double(freq1), Double(freq3), netLogLoss, todLogLoss]
            var extras = Dictionary(uniqueKeysWithValues: zip(Self.extrasKeys, values.map { Float($0) }))
            for (i, bin) in bins.enumerated() {
                extras["binN\(i)"] = Float(bin.n)
                extras["binNet\(i)"] = Float(bin.net)
                extras["binRule\(i)"] = Float(bin.rule)
            }
            return extras
        }

        init() {}
        init(extras: [String: Float]) {
            func int(_ key: String) -> Int { TinyNet.count(extras[key]) }
            n = int("preqN"); net1 = int("preqNet1"); net3 = int("preqNet3")
            tod1 = int("preqTod1"); tod3 = int("preqTod3"); freq1 = int("preqFreq1"); freq3 = int("preqFreq3")
            netLogLoss = Double(extras["preqNetLL"] ?? 0); todLogLoss = Double(extras["preqTodLL"] ?? 0)
            for i in bins.indices {
                func value(_ key: String) -> Double { Double(extras["\(key)\(i)"] ?? 0) }
                bins[i] = Bin(n: value("binN"), net: value("binNet"), rule: value("binRule"))
            }
        }
    }

    /// A trained net with what it needs to predict.
    struct Predictor: Sendable {
        let net: TinyNet
        let vocab: Vocabulary
        let temperature: Float
        /// Distinct hosts outside the vocabulary in the training window (P(other) is shared by them).
        let otherHosts: Int

        /// Class probabilities for one row of features (allocates: training-time use).
        func probabilities(_ event: Event) -> [Float] {
            var input = [Float](repeating: 0, count: Input.count)
            input.withUnsafeMutableBufferPointer { NextSiteModel.features(event, vocab: vocab, into: $0.baseAddress!) }
            var output = net.predict(input)
            output.withUnsafeMutableBufferPointer { NextSiteModel.softmax($0.baseAddress!, temperature: temperature) }
            return output
        }

        /// P(host) from class probabilities.
        func probability(of host: UInt64, in p: [Float]) -> Float {
            let c = vocab.classOf(host)
            return c == NextSiteModel.other ? p[c] / Float(max(1, otherHosts)) : p[c]
        }

        /// The vocabulary hosts, most likely first.
        func ranked(_ p: [Float]) -> [(host: UInt64, p: Float)] {
            vocab.hosts.enumerated().filter { $0.element != 0 }.map { ($0.element, p[$0.offset]) }.sorted { $0.p > $1.p }
        }
    }

    /// Scores `predictor` (nil: baselines only) on the events with `time > after`, the baselines
    /// learning from every event before each one.
    static func score(_ predictor: Predictor?, events: [Event], after: TimeInterval, fromIndex: Int = 0) -> Score {
        var baselines = Baselines()
        var score = Score()
        for (index, event) in events.enumerated() {
            if index >= fromIndex, event.time > after {
                let (tod, freq) = baselines.scores(at: event.localTime)
                let todTop = top(tod, 3), freqTop = top(freq, 3)
                score.n += 1
                if todTop.first == event.host { score.tod1 += 1 }
                if todTop.contains(event.host) { score.tod3 += 1 }
                if freqTop.first == event.host { score.freq1 += 1 }
                if freqTop.contains(event.host) { score.freq3 += 1 }
                score.todLogLoss += -log(max(1e-9, baselines.probability(of: event.host, in: tod)))
                if let predictor {
                    let p = predictor.probabilities(event)
                    let ranked = predictor.ranked(p).prefix(3)
                    if ranked.first?.host == event.host { score.net1 += 1 }
                    if ranked.contains(where: { $0.host == event.host }) { score.net3 += 1 }
                    score.addToBin(p: ranked.first?.p ?? 0, netRight: ranked.first?.host == event.host,
                                   ruleRight: todTop.first == event.host)
                    score.netLogLoss += -log(max(1e-9, Double(predictor.probability(of: event.host, in: p))))
                }
            }
            baselines.learn(event)
        }
        return score
    }

    // The existing minute alone rounds down, counting the same visits on every update.
    // Count events inside that minute too, including several in the same second.
    static func unseen(_ events: [Event], extras: [String: Float]) -> Int {
        guard let minute = extras["trainedThroughMinute"] else { return events.count }
        let since = Double(minute) * 60
        let within = events.filter { $0.time >= since && $0.time < since + 60 }.count
        let seen = TinyNet.count(extras["throughCount"], fallback: within)
        return events.filter { $0.time >= since + 60 }.count + max(0, within - seen)
    }

    static func markSeen(_ events: [Event], extras: inout [String: Float]) {
        guard let last = events.last else { return }
        let minute = (last.time / 60).rounded(.down)
        extras["trainedThroughMinute"] = Float(minute)
        extras["throughCount"] = Float(events.reversed().prefix(while: { $0.time >= minute * 60 }).count)
    }

    // MARK: Training

    struct Outcome: Sendable {
        let predictor: Predictor
        /// The net was replaced (false: the current one was kept, its scores updated).
        let adopted: Bool
        var extras: [String: Float]
        var score: Score
        var gate: Bool { extras["gate"] == 1 }
        let rows: Int
        let epochs: Int
    }

    static let minRows = 200

    static func trainingOptions(seed: UInt64) -> Trainer.Options {
        var options = Trainer.Options()
        options.learningRate = 3e-3
        options.batchSize = 32
        options.maxEpochs = 40
        options.patience = 4
        options.weightColumn = 1
        options.oldestWeight = 0.5
        options.seed = seed
        return options
    }

    /// One training on the whole journal. `current`: the net in use and its extras
    /// (`trainedThrough`, the accumulated prequential score). Nil when there are fewer than
    /// `minRows` target navigations.
    static func train(_ records: [NavRecord], current: Predictor?, currentExtras: [String: Float], now: TimeInterval) -> Outcome? {
        let events = events(records)
        guard events.count >= minRows else { return nil }
        let vocab = chooseVocabulary(records, previous: current?.vocab, now: now)
        let samples = samples(events, vocab: vocab)
        let objective = Trainer.Objective.rows(Trainer.softmaxClass(width: classes))
        let options = trainingOptions(seed: UInt64(events.count))
        let start = current.map(\.net) ?? TinyNet(sizes: sizes, seed: 0x4E44)
        guard let result = Trainer.train(start, on: samples, objective: objective, options: options) else { return nil }
        let adopt = Trainer.shouldAdopt(result, over: current?.net, samples: samples, objective: objective, options: options)

        // Temperature on the holdout (never trained on).
        let holdout = result.holdout
        let chosenNet = adopt ? result.net : current!.net
        let chosenVocab = adopt ? vocab : current!.vocab
        var labels: [Int] = []
        var logits: [Float] = []
        let holdoutEvents = Array(events[holdout])
        let holdoutSamples = adopt ? samples : self.samples(events, vocab: chosenVocab)
        logits = Trainer.outputs(of: chosenNet, on: holdoutSamples, rows: holdout)
        labels = holdoutEvents.map { chosenVocab.classOf($0.host) }
        let temperature = temperature(logits: logits, labels: labels)
        let otherHosts = Set(events.map(\.host).filter { !chosenVocab.contains($0) }).count
        let predictor = Predictor(net: chosenNet, vocab: chosenVocab, temperature: temperature, otherHosts: otherHosts)

        // Prequential: the net in use on what arrived since its training; at the first training,
        // the candidate on its holdout. Both only ever saw earlier navigations.
        var score = Score(extras: currentExtras)
        if let current, currentExtras["trainedThroughMinute"] != nil {
            score.add(Self.score(current, events: events, after: -.infinity, fromIndex: events.count - unseen(events, extras: currentExtras)))
        } else {
            let first = holdoutEvents.first?.time ?? now
            score.add(Self.score(predictor, events: events, after: first - 1))
        }

        // θ for a new tab guess: the lowest threshold whose holdout precision (top-1 among
        // guesses at or above it) is ≥ 60 % with ≥ 10 guesses; 0.95 (practically never) if none.
        var theta: Float = 0.95
        let probabilities = holdoutEvents.map { predictor.probabilities($0) }
        for step in stride(from: Float(0.2), through: 0.9, by: 0.05) {
            var guesses = 0, right = 0
            for (event, p) in zip(holdoutEvents, probabilities) {
                guard let best = predictor.ranked(p).first, best.p >= step else { continue }
                guesses += 1
                if best.host == event.host { right += 1 }
            }
            if guesses >= 10, Double(right) / Double(guesses) >= 0.6 { theta = step; break }
        }

        var extras = score.extras
        extras["temperature"] = temperature
        extras["theta"] = theta
        extras["otherHosts"] = Float(otherHosts)
        extras["vocabCheck"] = chosenVocab.check
        extras["gate"] = score.netEarned ? 1 : 0
        markSeen(events, extras: &extras)
        extras["holdoutLoss"] = result.holdoutLoss
        return Outcome(predictor: predictor, adopted: adopt, extras: extras, score: score, rows: events.count, epochs: result.epochs)
    }
}
