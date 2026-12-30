import Foundation

/// The search predictor's small persistent statistics (docs/predictive-preload.md, "Net A",
/// features 13 and 15–18): how often a candidate was picked from the bar, which candidate a
/// typed prefix led to, and the time-of-day / part-of-week pattern of a candidate's picks.
///
/// Keys are salted 64-bit hashes (salt: `Predict.directory/salt`), never the text or URL;
/// `Predict.forget()` deletes the salt, so old keys mean nothing. Counts decay exponentially
/// (half-life 30 days, applied lazily when read or bumped). At most `maxEntries` records:
/// beyond that the least picked (after decay) go, down to 90 % of the bound, so eviction is
/// one sort per ~400 new keys rather than one per commit.
///
/// It also keeps Net A's prequential record (`Prequential`): every commit scored, when it is
/// logged, by the net that was live then and by the rules.
///
/// A value type: the coordinator owns it on the main thread and hands a copy to the I/O
/// queue to write. File (`search.stats`), little-endian: "KTPS", UInt32 version (2), UInt32
/// record count, per record UInt64 key, Float32 day stamp, 11 × Float32 values; then UInt32
/// count and the `Prequential` values as Float32 (version 2 only; a version 1 file reads with
/// an empty record); UInt32 FNV-1a of everything before it. 56 bytes per record: 229 KB when
/// full.
struct SearchPredictorStats: Sendable {
    static let maxEntries = 4_096
    static let halfLifeDays: Float = 30
    /// 3-hour blocks of the day.
    static let blocks = 8
    /// Value slots in a record: [0] picks, [1…8] picks per 3-hour block, [9] weekday picks,
    /// [10] weekend picks. Prefix totals and prefix→candidate pairs use [0] only.
    static let valueCount = 11

    struct Record: Sendable {
        /// Days since the reference date at the last bump (decay is applied from here).
        var day: Float
        var values: SIMD16<Float>
    }

    enum Tag: UInt8 { case candidate = 1, prefix = 2, pair = 3 }

    let salt: UInt64
    private(set) var records: [UInt64: Record] = [:]
    var prequential = Prequential()

    init(salt: UInt64) { self.salt = salt }

    var count: Int { records.count }

    // MARK: Keys

    /// FNV-1a 64 over the salt, a tag and the text(s), then a SplitMix finaliser so that
    /// near-identical texts land far apart. Walks UTF-8 in place: no allocation.
    func key(_ tag: Tag, _ a: String, _ b: String = "") -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        @inline(__always) func mix(_ byte: UInt8) { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
        withUnsafeBytes(of: salt.littleEndian) { for byte in $0 { mix(byte) } }
        mix(tag.rawValue)
        for byte in a.utf8 { mix(byte) }
        mix(0)
        for byte in b.utf8 { mix(byte) }
        hash ^= hash >> 30
        hash &*= 0xBF58_476D_1CE4_E5B9
        hash ^= hash >> 27
        hash &*= 0x94D0_49BB_1331_11EB
        return hash ^ (hash >> 31)
    }

    // MARK: Values

    @inline(__always)
    static func decay(from stamp: Float, to day: Float) -> Float {
        exp2(-max(0, day - stamp) / halfLifeDays)
    }

    /// The raw record (values as of its day stamp), if any.
    func record(_ key: UInt64) -> Record? { records[key] }

    /// The record's values decayed to `day`; zeros when there is none.
    func values(_ key: UInt64, day: Float) -> SIMD16<Float> {
        guard let record = records[key] else { return SIMD16<Float>(repeating: 0) }
        return record.values * Self.decay(from: record.day, to: day)
    }

    /// One pick, decayed to `day` first. `block`/`weekend` also count the time pattern.
    mutating func bump(_ key: UInt64, day: Float, block: Int? = nil, weekend: Bool? = nil) {
        var record = records[key] ?? Record(day: day, values: SIMD16<Float>(repeating: 0))
        record.values *= Self.decay(from: record.day, to: day)
        record.day = max(record.day, day)
        record.values[0] += 1
        if let block { record.values[1 + min(max(block, 0), Self.blocks - 1)] += 1 }
        if let weekend { record.values[weekend ? 10 : 9] += 1 }
        records[key] = record
    }

    /// The user opened `candidate` (its identity key) after typing texts whose ≤ 8-character
    /// prefixes are `prefixes`, at `time`.
    mutating func recordPick(_ candidate: String, prefixes: [String], time: SearchTime) {
        bump(key(.candidate, candidate), day: time.day, block: time.block, weekend: time.weekend)
        for prefix in prefixes {
            bump(key(.prefix, prefix), day: time.day)
            bump(key(.pair, prefix, candidate), day: time.day)
        }
        evictIfNeeded(day: time.day)
    }

    /// Over the bound: drop the least picked (after decay) down to 90 % of it.
    mutating func evictIfNeeded(day: Float) {
        guard records.count > Self.maxEntries else { return }
        let keep = Self.maxEntries * 9 / 10
        let ranked = records.map { ($0.key, $0.value.values[0] * Self.decay(from: $0.value.day, to: day)) }
            .sorted { $0.1 > $1.1 }
        var kept: [UInt64: Record] = [:]
        kept.reserveCapacity(keep)
        for (key, _) in ranked.prefix(keep) { kept[key] = records[key] }
        records = kept
    }

    // MARK: File

    static let magic: UInt32 = 0x5350_544B // "KTPS"
    static let version: UInt32 = 2
    static let recordBytes = 8 + 4 + 4 * valueCount

    func encoded() -> Data {
        var data = Data()
        data.reserveCapacity(16 + records.count * Self.recordBytes)
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        put(Self.magic)
        put(Self.version)
        put(UInt32(records.count))
        for (key, record) in records {
            put(key)
            put(record.day.bitPattern)
            for i in 0..<Self.valueCount { put(record.values[i].bitPattern) }
        }
        put(UInt32(prequential.values.count))
        for value in prequential.values { put(value.bitPattern) }
        put(data.withUnsafeBytes { TinyNet.checksum($0) })
        return data
    }

    /// Nil for anything that isn't an intact file of this version (it is then started anew).
    static func decode(_ data: Data, salt: UInt64) -> SearchPredictorStats? {
        guard data.count >= 16 else { return nil }
        return data.withUnsafeBytes { raw -> SearchPredictorStats? in
            func u32(_ at: Int) -> UInt32 { UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }
            let body = UnsafeRawBufferPointer(rebasing: raw[0..<(raw.count - 4)])
            let fileVersion = u32(4)
            guard u32(raw.count - 4) == TinyNet.checksum(body), u32(0) == magic, fileVersion == 1 || fileVersion == version else { return nil }
            let count = Int(u32(8))
            guard count <= maxEntries * 2 else { return nil }
            let recordsEnd = 12 + count * recordBytes
            var prequential = Prequential()
            if fileVersion == 1 {
                guard raw.count == recordsEnd + 4 else { return nil }
            } else {
                guard raw.count >= recordsEnd + 8 else { return nil }
                let stored = Int(u32(recordsEnd))
                guard raw.count == recordsEnd + 8 + 4 * stored else { return nil }
                // Another length (a later layout): the record starts again, the counts stay.
                if stored == Prequential.count {
                    for i in 0..<stored {
                        let value = Float(bitPattern: u32(recordsEnd + 4 + 4 * i))
                        // Counts and score sums never get near 1e9; `plattSamples` converts them to Int.
                        guard value.isFinite, abs(value) <= 1e9 else { return nil }
                        prequential.values[i] = value
                    }
                }
            }
            var stats = SearchPredictorStats(salt: salt)
            stats.records.reserveCapacity(count)
            for i in 0..<count {
                let base = 12 + i * recordBytes
                let key = UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: base, as: UInt64.self))
                let day = Float(bitPattern: u32(base + 8))
                var values = SIMD16<Float>(repeating: 0)
                for v in 0..<valueCount {
                    let value = Float(bitPattern: u32(base + 12 + 4 * v))
                    guard value.isFinite, value >= 0 else { return nil }
                    values[v] = value
                }
                guard day.isFinite else { return nil }
                stats.records[key] = Record(day: day, values: values)
            }
            stats.prequential = prequential
            return stats
        }
    }
}

// MARK: - Prequential record

extension SearchPredictorStats {
    /// Net A's prequential evaluation (docs/predict-nets/net-a-search.md, "Gate"): each commit is
    /// scored when it is logged, by the net that is live then (its snapshots' scores) and by the
    /// rules, before any training has seen it. Decayed per scored commit, so it describes the
    /// recent commits and follows the net as it is retrained.
    ///
    /// - gate: decayed (× 0.98 per commit: ~50 commits) net and rule top-1 over the commits'
    ///   snapshots (weighted like the samples), and the commits scored (not decayed);
    /// - calibration: the net's raw listwise score (logit of P) in 12 bins over [−6, 6], with
    ///   count, opened and score sum (× 0.995 per commit): Platt's data besides the holdout;
    /// - loads: the calibrated p of each snapshot's top-1 that would load hidden, in 10 bins of
    ///   0.1, with count and right (× 0.995): θ is chosen here;
    /// - logging: commits and abandoned sessions logged (not decayed; abandoned ones are capped).
    struct Prequential: Sendable, Equatable {
        static let decay: Float = 0.98
        static let binDecay: Float = 0.995
        /// Commits scored before the net may rank: none (the owner's rule, Dec 11: a net ranks as
        /// soon as it beats the rules on the user's own commits; it was 30).
        static let minCommits: Float = 1
        static let scoreBins = 12
        static let scoreRange: ClosedRange<Float> = -6...6
        static let topBins = 10

        enum Slot {
            static let scored = 0, weight = 1, netRight = 2, ruleRight = 3, commitsLogged = 4, abandonedLogged = 5
            static let scores = 6
            static let tops = scores + 3 * Prequential.scoreBins
        }
        static let count = Slot.tops + 2 * topBins

        var values = [Float](repeating: 0, count: Prequential.count)

        /// One snapshot of a commit as the live net and the rules saw it.
        struct Snapshot {
            /// Raw listwise probabilities (`SearchNet.listwise`), one per candidate.
            var raw: [Float]
            /// Calibrated, one per candidate.
            var calibrated: [Float]
            /// The opened candidate's index (nil: not in this list, or an abandoned session).
            var label: Int?
            var ruleTop: Int?
            var weight: Float
            /// The net's top-1 here could load hidden (not an open tab, typed URL or short search).
            var topMayLoad: Bool
        }

        var scored: Float { values[Slot.scored] }
        var netTop1: Float { values[Slot.weight] > 0 ? values[Slot.netRight] / values[Slot.weight] : 0 }
        var ruleTop1: Float { values[Slot.weight] > 0 ? values[Slot.ruleRight] / values[Slot.weight] : 0 }
        var commitsLogged: Float { values[Slot.commitsLogged] }
        var abandonedLogged: Float { values[Slot.abandonedLogged] }

        /// The net ranks: its recent top-1 on the user's real commits (each scored before any
        /// training saw it) beats the rules' on the same commits.
        var gateOpen: Bool { scored >= Self.minCommits && values[Slot.netRight] > values[Slot.ruleRight] }

        /// An abandoned session may be logged: at most one for every two commits (+ 5).
        var mayLogAbandoned: Bool { abandonedLogged < 0.5 * commitsLogged + 5 }

        mutating func noteLogged(abandoned: Bool) { values[abandoned ? Slot.abandonedLogged : Slot.commitsLogged] += 1 }

        /// Scores one commit (`abandoned`: nothing was opened; it counts for calibration and
        /// loads only, not for top-1).
        mutating func record(_ snapshots: [Snapshot], abandoned: Bool) {
            guard !snapshots.isEmpty else { return }
            for i in Slot.scores..<Self.count { values[i] *= Self.binDecay }
            for snapshot in snapshots {
                let w = snapshot.weight
                for (i, p) in snapshot.raw.enumerated() {
                    let score = SearchNet.logit(p)
                    let bin = Self.bin(score)
                    values[Slot.scores + 3 * bin] += w
                    if snapshot.label == i { values[Slot.scores + 3 * bin + 1] += w }
                    values[Slot.scores + 3 * bin + 2] += w * score
                }
                if snapshot.topMayLoad, let top = SearchNet.argmax(snapshot.raw) {
                    let bin = min(Self.topBins - 1, max(0, Int(snapshot.calibrated[top] * Float(Self.topBins))))
                    values[Slot.tops + 2 * bin] += w
                    if snapshot.label == top { values[Slot.tops + 2 * bin + 1] += w }
                }
            }
            guard !abandoned else { return }
            var total: Float = 0, net: Float = 0, rule: Float = 0
            for snapshot in snapshots {
                total += snapshot.weight
                if let label = snapshot.label {
                    if SearchNet.argmax(snapshot.raw) == label { net += snapshot.weight }
                    if snapshot.ruleTop == label { rule += snapshot.weight }
                }
            }
            guard total > 0 else { return }
            for slot in [Slot.weight, Slot.netRight, Slot.ruleRight] { values[slot] *= Self.decay }
            values[Slot.scored] += 1
            values[Slot.weight] += 1
            values[Slot.netRight] += net / total
            values[Slot.ruleRight] += rule / total
        }

        static func bin(_ score: Float) -> Int {
            let span = scoreRange.upperBound - scoreRange.lowerBound
            return min(scoreBins - 1, max(0, Int((score - scoreRange.lowerBound) / span * Float(scoreBins))))
        }

        /// Pseudo-samples for `Trainer.platt`: each score bin as its mean score, its (rounded)
        /// count and opened share, at most `perBin` per bin.
        func plattSamples(perBin: Int = 200) -> (scores: [Float], labels: [Bool]) {
            var scores: [Float] = [], labels: [Bool] = []
            for bin in 0..<Self.scoreBins {
                let n = values[Slot.scores + 3 * bin]
                guard n >= 0.5 else { continue }
                let count = min(Int(n.rounded()), perBin)
                let opened = max(0, min(Int((values[Slot.scores + 3 * bin + 1] / n * Float(count)).rounded()), count))   // never a negative repeat count
                let mean = values[Slot.scores + 3 * bin + 2] / n
                scores += repeatElement(mean, count: count)
                labels += repeatElement(true, count: opened)
                labels += repeatElement(false, count: count - opened)
            }
            return (scores, labels)
        }

        /// θ from the loads: the lowest of 0.4, 0.5 … 0.9 at which the top picks with p ≥ θ
        /// were right ≥ 70 % of the time, over ≥ 10 of them, and those in [θ, θ + 0.1) at least
        /// half the time (when there are ≥ 5: a band that is mostly wrong is not worth loading
        /// even when the sure ones above it lift the total); 0.9 when there were enough at some
        /// θ but none qualified; nil when there are too few to say.
        func theta() -> Float? {
            var enough = false
            for step in 4...9 {
                var n: Float = 0, right: Float = 0
                for bin in step..<Self.topBins {
                    n += values[Slot.tops + 2 * bin]
                    right += values[Slot.tops + 2 * bin + 1]
                }
                guard n >= 10 else { continue }
                enough = true
                let band = values[Slot.tops + 2 * step], bandRight = values[Slot.tops + 2 * step + 1]
                if right / n >= SearchNet.targetPrecision, band < 5 || bandRight / band >= 0.5 { return Float(step) / 10 }
            }
            return enough ? SearchNet.thetaRange.upperBound : nil
        }

        /// Reliability of the loads: (mean p, right share, count) per top bin with any count.
        var loadBins: [(p: Float, right: Float, count: Float)] {
            (0..<Self.topBins).compactMap { bin in
                let n = values[Slot.tops + 2 * bin]
                return n > 0 ? ((Float(bin) + 0.5) / Float(Self.topBins), values[Slot.tops + 2 * bin + 1] / n, n) : nil
            }
        }
    }
}
