import Foundation

/// Net A, the search ranker (docs/predictive-preload.md, "Net A: search ranker";
/// docs/predict-nets/net-a-search.md): its sample layout, the listwise scores and their
/// calibration, the decision rule, training with never-regress, and the migration of schema 1
/// samples. Pure functions of their arguments, run on the predictor's I/O queue (utility QoS),
/// never on the main thread (scoring one snapshot excepted: that is the keystroke path).
enum SearchNet {
    /// 29 → 32 → 16 → 1: 1,505 parameters.
    static let sizes = [SearchFeatures.count, 32, 16, 1]
    static let schemaVersion: UInt32 = 2

    /// A sample row: the 29 features, then five targets.
    /// - label: 1 for the candidate the user opened, else 0 (an abandoned session: all 0);
    /// - group: the snapshot the row belongs to (rows of one snapshot are contiguous; the id is
    ///   the store's row count when the snapshot was appended, mod 2²⁴, exact in Float32;
    ///   negative for the pretraining's synthetic snapshots);
    /// - ruleTop: 1 for the rule scorer's top-1 of that snapshot;
    /// - commit: the commit (or abandoned session) the snapshot was logged for (same numbering);
    /// - weight: the snapshot's weight in the loss (`weights(typedLengths:)`).
    enum Column {
        static let label = 29, group = 30, ruleTop = 31, commit = 32, weight = 33
    }
    /// The same columns relative to the targets (what `Trainer` is given).
    enum Target {
        static let label = 0, group = 1, ruleTop = 2, commit = 3, weight = 4
    }
    static let targetWidth = 5
    static let width = 34
    /// SampleStore capacity: ~600 commits of ~6 snapshots × 8 candidates; 4.2 MB.
    static let capacity = 30_000

    /// Schema 1 (`search.samples`): 24 features, then label, group, ruleTop, commit.
    enum V1 {
        static let features = 24, width = 28, capacity = 20_000
        static let label = 24, group = 25, ruleTop = 26, commit = 27
    }

    // MARK: Scores

    /// The listwise probabilities of one snapshot from its logits, in place:
    /// P(i opened) = e^zᵢ / (1 + Σ e^zⱼ) (the 1 is "none of them": `Trainer.softmaxGroup`).
    static func listwise(_ z: UnsafeMutablePointer<Float>, count: Int) {
        guard count > 0 else { return }
        // A logit that overflowed (huge weights from a file) or NaN would turn every probability
        // into NaN, which the statistics' bins then convert to Int (a trap): bounded first.
        for i in 0..<count where !z[i].isFinite { z[i] = z[i] > 0 ? .greatestFiniteMagnitude : -.greatestFiniteMagnitude }
        var top: Float = 0
        for i in 0..<count { top = max(top, z[i]) }
        var sum = Foundation.exp(-top)
        for i in 0..<count {
            z[i] = Foundation.exp(z[i] - top)
            sum += z[i]
        }
        for i in 0..<count { z[i] /= sum }
    }

    /// The score Platt scaling works on: logit(P), clamped to ±12.
    static func logit(_ p: Float) -> Float {
        let q = min(max(p, 6e-6), 1 - 6e-6)
        return Foundation.log(q / (1 - q))
    }

    /// σ(a · logit(P) + b): a probability that is right as often as it says.
    static func calibrated(_ p: Float, a: Float, b: Float) -> Float {
        TinyNet.sigmoid(a * logit(p) + b)
    }

    static func argmax(_ values: [Float]) -> Int? {
        var best: Int?
        for (i, v) in values.enumerated() where best == nil || v > values[best!] { best = i }
        return best
    }

    /// Could this candidate (its feature row) load hidden as #1? Not an open tab, not a typed
    /// URL, not a search under 3 characters (SearchPredictor.decide).
    static func mayLoad(_ row: UnsafePointer<Float>) -> Bool {
        let isSearch = row[7] == 1 || row[8] == 1
        let typedLength = (row[0] * 20).rounded()
        return !(row[10] == 1 || row[6] == 1 || (isSearch && typedLength < 3))
    }

    // MARK: Weights

    /// Snapshots of one session, by typed length: 1 / (1 + 0.25 (length − 1)), normalised so a
    /// session weighs min(snapshots, 3) (a commit's worth in schema 1), times `factor`. One
    /// character 1, three 0.67, five 0.5, ten 0.31 before the normalisation: a right guess
    /// early saves the most time.
    static func weights(typedLengths: [Int], factor: Float = 1) -> [Float] {
        let raw = typedLengths.map { 1 / (1 + 0.25 * Float(max($0, 1) - 1)) }
        let total = raw.reduce(0, +)
        guard total > 0 else { return raw }
        let budget = Float(min(typedLengths.count, 3)) * factor
        return raw.map { $0 / total * budget }
    }

    /// An abandoned session (Esc, blur after ≥ 2 characters) weighs half a commit.
    static let abandonedWeight: Float = 0.5

    // MARK: Decision

    /// θ when nothing says otherwise: a calibrated p₁ ≥ 0.5 is right at least half the time.
    static let defaultTheta: Float = 0.5
    /// #2 and #3 get their connection opened at this probability.
    static let connect: Float = 0.15

    /// p is calibrated: the chance that #1 is what the user opens. Load it when p₁ ≥ θ. (Schema 1
    /// also asked for a margin over p₂ or p₁ ≥ 0.8, a guard for independent, uncalibrated
    /// sigmoids; for listwise probabilities p₁ alone is the expected value of the load.)
    static func loadsFirst(p1: Float, p2: Float, theta: Float) -> Bool {
        p1 >= theta
    }

    /// θ: the lowest threshold whose precision is ≥ 70 %, within [0.4, 0.9].
    static let thetaRange: ClosedRange<Float> = 0.4...0.9
    static let targetPrecision: Float = 0.7
    /// Fewer holdout loads than this at a threshold say nothing about its precision.
    static let minLoadsForPrecision = 3

    // MARK: Evaluation

    struct Evaluation: Sendable {
        /// Holdout snapshots compared (with something opened in them).
        var snapshots = 0
        var netTop1: Float = 0
        var ruleTop1: Float = 0
        var theta: Float = defaultTheta
        /// Holdout precision of the loads at θ (0 when none load).
        var precision: Float = 0
        var loads = 0
        /// Expected calibration error of the probabilities over every holdout row.
        var calibrationError: Float = 0
    }

    /// Commits among the stored rows: commit ids (≥ 0) with something opened in them.
    static func commits(in samples: Trainer.Samples) -> Int {
        var count = 0
        var last: Float = -1, counted = true
        samples.values.withUnsafeBufferPointer { values in
            for row in 0..<samples.rows {
                let id = values[row * width + Column.commit]
                if id != last { last = id; counted = false }
                if !counted, id >= 0, values[row * width + Column.label] == 1 { count += 1; counted = true }
            }
        }
        return count
    }

    /// The snapshots in `rows`, as row ranges. A snapshot cut by the start of the range (its
    /// first rows are before it) is left out.
    static func snapshots(in samples: Trainer.Samples, rows: Range<Int>) -> [Range<Int>] {
        Trainer.units(of: samples, rows: rows, objective: objective)
    }

    /// Listwise probabilities of `net` for `rows` (whole snapshots; a cut one at the start is 0).
    static func probabilities(of net: TinyNet, on samples: Trainer.Samples, rows: Range<Int>) -> [Float] {
        var out = Trainer.outputs(of: net, on: samples, rows: rows)
        guard out.count == rows.count else { return [] }
        let groups = snapshots(in: samples, rows: rows)
        var covered = [Bool](repeating: false, count: rows.count)
        out.withUnsafeMutableBufferPointer { buffer in
            for group in groups {
                listwise(buffer.baseAddress! + (group.lowerBound - rows.lowerBound), count: group.count)
                for row in group { covered[row - rows.lowerBound] = true }
            }
        }
        for i in covered.indices where !covered[i] { out[i] = 0 }
        return out
    }

    /// Top-1 accuracy of the net (`probabilities`, one per row of `rows`) and of the rules on
    /// the same snapshots (those with something opened; synthetic ones are left out), and θ
    /// calibrated on them (an abandoned snapshot's would-be load counts as a wrong one).
    static func evaluate(_ probabilities: [Float], samples: Trainer.Samples, rows: Range<Int>, synthetic: Bool = false) -> Evaluation {
        var result = Evaluation()
        guard probabilities.count == rows.count else { return result }
        var outcomes: [(p1: Float, p2: Float, correct: Bool)] = []
        var netRight = 0, ruleRight = 0, counted = 0
        var allP: [Float] = [], allLabels: [Bool] = []
        samples.values.withUnsafeBufferPointer { values in
            for snapshot in snapshots(in: samples, rows: rows) {
                guard synthetic || values[snapshot.lowerBound * width + Column.commit] >= 0 else { continue }
                var best = -1, p1: Float = -1, p2: Float = 0
                var ruleCorrect = false, opened = false
                for row in snapshot {
                    let p = probabilities[row - rows.lowerBound]
                    let label = values[row * width + Column.label] == 1
                    if p > p1 { p2 = max(p1, 0); p1 = p; best = row } else if p > p2 { p2 = p }
                    if values[row * width + Column.ruleTop] == 1, label { ruleCorrect = true }
                    opened = opened || label
                    allP.append(p)
                    allLabels.append(label)
                }
                let correct = best >= 0 && values[best * width + Column.label] == 1
                if opened {
                    counted += 1
                    if correct { netRight += 1 }
                    if ruleCorrect { ruleRight += 1 }
                }
                // θ is about hidden loads: a top pick that never loads early says nothing about them.
                if best >= 0 {
                    guard mayLoad(values.baseAddress! + best * width) else { continue }
                }
                outcomes.append((p1, p2, correct))
            }
        }
        result.snapshots = counted
        result.calibrationError = Trainer.calibrationError(allP, labels: allLabels)
        if counted > 0 {
            result.netTop1 = Float(netRight) / Float(counted)
            result.ruleTop1 = Float(ruleRight) / Float(counted)
        }
        // Thresholds in steps of 0.01: the first whose loads are ≥ 70 % right. Too few loads at
        // every threshold: the default; enough somewhere but never right enough: the top.
        var enough = false
        for step in 0...Int(((thetaRange.upperBound - thetaRange.lowerBound) * 100).rounded()) {
            let theta = thetaRange.lowerBound + Float(step) / 100
            let loads = outcomes.filter { loadsFirst(p1: $0.p1, p2: $0.p2, theta: theta) }
            let right = loads.filter(\.correct).count
            let precision = loads.isEmpty ? 0 : Float(right) / Float(loads.count)
            guard loads.count >= minLoadsForPrecision else { continue }
            enough = true
            if precision >= targetPrecision {
                result.theta = theta
                result.precision = precision
                result.loads = loads.count
                return result
            }
        }
        result.theta = enough ? thetaRange.upperBound : defaultTheta
        let final = outcomes.filter { loadsFirst(p1: $0.p1, p2: $0.p2, theta: result.theta) }
        result.loads = final.count
        result.precision = final.isEmpty ? 0 : Float(final.filter(\.correct).count) / Float(final.count)
        return result
    }

    // MARK: Training

    /// Listwise softmax over each snapshot with the implicit "none" option.
    static let objective = Trainer.Objective.groups(Trainer.softmaxGroup(label: Target.label, none: true), column: Target.group)

    struct Outcome: Sendable {
        var net: TinyNet
        /// The trained net replaced the old one (never regress: false when it was worse).
        let adopted: Bool
        /// Of the kept net on the holdout, calibrated.
        let evaluation: Evaluation
        /// Real commits stored.
        let commits: Int
        /// Platt scaling of the kept net.
        let a: Float
        let b: Float
        let theta: Float
        /// Synthetic rows trained on (0: none).
        let syntheticRows: Int

        var feedback: [String: Float] = [:]
        var extras: [String: Float] {
            feedback.merging(["theta": theta, "a": a, "b": b, "precision": evaluation.precision, "commits": Float(commits),
             "netTop1": evaluation.netTop1, "ruleTop1": evaluation.ruleTop1, "ece": evaluation.calibrationError,
             "synthetic": Float(syntheticRows)]) { _, new in new }
        }
    }

    /// Trains from `start` (default: `current`, or a fresh seeded net) on `synthetic` (older,
    /// weighted low; nil: none) then every stored row, keeps `current` unless the new net is no
    /// worse on the holdout, then calibrates the kept net (Platt on the holdout's real rows and
    /// the prequential score bins) and θ (the prequential loads when they say enough, else the
    /// holdout's). Nil when there is too little to train on.
    static func train(_ samples: Trainer.Samples, synthetic: Trainer.Samples? = nil, current: TinyNet?,
                      prequential: SearchPredictorStats.Prequential = .init(), start: TinyNet? = nil,
                      options: Trainer.Options = Trainer.Options()) -> Outcome? {
        var options = options
        options.weightColumn = Target.weight
        let all: Trainer.Samples
        if let synthetic, synthetic.rows > 0 {
            all = Trainer.Samples(values: synthetic.values + samples.values, rows: synthetic.rows + samples.rows,
                                  inputWidth: SearchFeatures.count, targetWidth: targetWidth)
        } else {
            all = samples
        }
        #if os(macOS)
        options.oldestWeight = 0.5
        #endif
        let start = start ?? current ?? TinyNet(sizes: sizes, seed: 1)
        guard let result = Trainer.train(start, on: all, objective: objective, options: options) else { return nil }
        let adopted = Trainer.shouldAdopt(result, over: current, samples: all, objective: objective, options: options)
        let net = adopted ? result.net : (current ?? result.net)

        // Platt: the holdout's real rows (synthetic ones only when there is nothing else), plus
        // what the live nets scored on the commits as they came.
        let raw = probabilities(of: net, on: all, rows: result.holdout)
        var scores: [Float] = [], labels: [Bool] = [], syntheticScores: [Float] = [], syntheticLabels: [Bool] = []
        all.values.withUnsafeBufferPointer { values in
            for (i, row) in result.holdout.enumerated() {
                let label = values[row * width + Column.label] == 1
                if values[row * width + Column.commit] >= 0 {
                    scores.append(logit(raw[i])); labels.append(label)
                } else {
                    syntheticScores.append(logit(raw[i])); syntheticLabels.append(label)
                }
            }
        }
        let onlySynthetic = scores.isEmpty
        if onlySynthetic { scores = syntheticScores; labels = syntheticLabels }
        let pseudo = prequential.plattSamples()
        let (a, b) = Trainer.platt(scores: scores + pseudo.scores, labels: labels + pseudo.labels)
        let calibratedHoldout = raw.map { calibrated($0, a: a, b: b) }
        let evaluation = evaluate(calibratedHoldout, samples: all, rows: result.holdout, synthetic: onlySynthetic)
        let theta = prequential.theta() ?? evaluation.theta
        return Outcome(net: net, adopted: adopted, evaluation: evaluation, commits: commits(in: samples),
                       a: a, b: b, theta: theta, syntheticRows: synthetic?.rows ?? 0)
    }

    // MARK: Schema 1 samples

    /// Schema 1 rows (`V1.width` wide, oldest first) as schema 2 rows: features 0–23 as they
    /// were; 24 (the rules' pick) from the rule top-1 column and the features the rules read;
    /// 25–28 (pick recency, streak, site prior and its flag) 0, what a candidate without them
    /// reads; group and commit renumbered from 0 (the first row's index in the new store);
    /// weights as for new samples (from the typed length, feature 0).
    static func migrate(v1 values: [Float], rows: Int) -> [Float] {
        guard rows > 0, values.count == rows * V1.width else { return [] }
        var out = [Float](repeating: 0, count: rows * width)
        let minVisits = Float(log1p(3.0) / log1p(1000.0)) - 1e-6
        // Snapshots and commits as row ranges.
        var groups: [Range<Int>] = []
        var row = 0
        while row < rows {
            let id = values[row * V1.width + V1.group]
            var end = row + 1
            while end < rows, values[end * V1.width + V1.group] == id { end += 1 }
            groups.append(row..<end)
            row = end
        }
        var g = 0
        while g < groups.count {
            let commit = values[groups[g].lowerBound * V1.width + V1.commit]
            var last = g + 1
            while last < groups.count, values[groups[last].lowerBound * V1.width + V1.commit] == commit { last += 1 }
            let commitGroups = groups[g..<last]
            let lengths = commitGroups.map { Int((values[$0.lowerBound * V1.width] * 20).rounded()) }
            let weights = weights(typedLengths: lengths)
            let commitID = Float(commitGroups.first!.lowerBound % (1 << 24))
            for (k, group) in commitGroups.enumerated() {
                let groupID = Float(group.lowerBound % (1 << 24))
                for r in group {
                    let source = r * V1.width, target = r * width
                    for f in 0..<V1.features { out[target + f] = values[source + f] }
                    let ruleTop = values[source + V1.ruleTop] == 1
                    let length = (values[source] * 20).rounded()
                    let historyPick = values[source + 9] == 1 && values[source + 12] >= minVisits && length >= 2
                        && (values[source + 2] == 1 || values[source + 3] == 1)
                    let searchPick = values[source + 7] == 1 && length >= 3
                    out[target + 24] = ruleTop && (historyPick || searchPick) ? 1 : 0
                    out[target + Column.label] = values[source + V1.label]
                    out[target + Column.group] = groupID
                    out[target + Column.ruleTop] = values[source + V1.ruleTop]
                    out[target + Column.commit] = commitID
                    out[target + Column.weight] = weights[k]
                }
            }
            g = last
        }
        return out
    }
}
