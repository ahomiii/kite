import Foundation

/// Trains a `TinyNet` (docs/predictive-preload.md, "ML core"): mini-batch Adam (lr 1e-3,
/// β 0.9 / 0.999, ε 1e-8, L2 1e-4 on weights, not biases), batches of 64, up to 8 epochs,
/// early stop on a holdout = the newest 10 % of the rows (rows are in time order; the
/// holdout is never trained on). Gradients are clipped to a global norm of 5 and a batch
/// with a non-finite loss or gradient is skipped, so one bad sample can't blow the net up;
/// a net with a non-finite parameter is never returned.
///
/// Public surface:
///
///     let samples = Trainer.Samples(values: v, rows: n, inputWidth: 24, targetWidth: 1)
///     guard let result = Trainer.train(TinyNet(sizes: [24, 32, 16, 1], seed: 1),
///                                      on: samples, loss: Trainer.binaryCrossEntropy) else { … }
///     if Trainer.shouldAdopt(result, over: currentNet, samples: samples, loss: Trainer.binaryCrossEntropy) { … }
///     Trainer.meanLoss(of: net, on: samples, rows: result.holdout, loss: …)
///     Trainer.outputs(of: net, on: samples, rows: result.holdout)   // for calibration / metrics
///     Trainer.binaryCrossEntropy   // Net A: output [logit], target [label 0…1]
///     Trainer.landingLoss          // Net B: output [μ, log σ, gate logit], target [ended on a tab 0/1, position 0…1]
///
/// Everything is a pure function of its arguments (no shared state): run it on a
/// background queue at utility QoS; never on the main thread.
///
/// Measured (M1 Pro): 20,000 rows × 24 inputs, net 24-32-16-1, 8 full epochs:
/// 53 ms with -Osize (1.8 s in a debug build, where the per-parameter Adam loop is slow).
enum Trainer {
    /// One row's loss: reads the net's `output` and the row's `target`, writes dLoss/dOutput
    /// to `gradient` (outputCount floats) and returns the loss. Called once per row.
    typealias Loss = @Sendable (_ output: UnsafePointer<Float>, _ target: UnsafePointer<Float>, _ gradient: UnsafeMutablePointer<Float>) -> Float

    /// Rows in time order (oldest first), each `inputWidth` inputs followed by `targetWidth`
    /// targets: exactly a `SampleStore` record of width inputWidth + targetWidth, so
    /// `readAll()` feeds it without a copy.
    struct Samples: Sendable {
        let values: [Float]
        let rows: Int
        let inputWidth: Int
        let targetWidth: Int
        var width: Int { inputWidth + targetWidth }

        init(values: [Float], rows: Int, inputWidth: Int, targetWidth: Int) {
            precondition(inputWidth > 0 && targetWidth > 0 && values.count == rows * (inputWidth + targetWidth),
                         "Trainer.Samples: \(values.count) values is not \(rows) rows of \(inputWidth) + \(targetWidth)")
            self.values = values
            self.rows = rows
            self.inputWidth = inputWidth
            self.targetWidth = targetWidth
        }

        /// Where the holdout starts, when it isn't the newest 10 %.
        var holdoutStart: Int?
        /// The newest 10 % (at least one row): the holdout.
        var holdout: Range<Int> { (holdoutStart ?? max(0, rows - max(1, rows / 10)))..<rows }
    }

    struct Options: Sendable {
        var learningRate: Float = 1e-3
        var beta1: Float = 0.9
        var beta2: Float = 0.999
        var epsilon: Float = 1e-8
        var weightDecay: Float = 1e-4
        var batchSize = 64
        var maxEpochs = 8
        /// Epochs without a better holdout loss before stopping.
        var patience = 2
        var maxGradientNorm: Float = 5
        /// Seeds the shuffles: the same samples, start net and seed give the same net.
        var seed: UInt64 = 0x4B49_5445
        /// Target column holding each row's weight (≥ 0; a group takes its first row's), or nil
        /// for equal weights. The mean loss is over the weights.
        var weightColumn: Int?
        /// Training only. The oldest unit gets this fraction of the newest unit's weight.
        var oldestWeight: Float = 1
        init() {}
    }

    struct Result: Sendable {
        /// The parameters with the best holdout loss seen (the start net if no epoch beat it).
        let net: TinyNet
        /// Mean loss of `net` on the training rows and on the holdout.
        let trainLoss: Float
        let holdoutLoss: Float
        /// The start net's holdout loss.
        let initialHoldoutLoss: Float
        /// Epochs run (early stopping may end before `maxEpochs`).
        let epochs: Int
        /// The holdout rows (never trained on): compare nets and calibrate thresholds here.
        let holdout: Range<Int>
    }

    /// What a training minimises.
    /// - `rows`: one loss per row (`Loss`), the mean over rows (weighted: see `Options.weightColumn`).
    /// - `groups`: one loss per group of rows (`GroupLoss`); the rows of a group share the value
    ///   of target column `column` and are contiguous (a snapshot of the address bar's rows, the
    ///   links on screen at one moment). Batches and the holdout are cut at group boundaries and
    ///   the mean is over groups. Listwise losses (`Trainer.softmaxGroup`) need this.
    enum Objective: Sendable {
        case rows(Loss)
        case groups(GroupLoss, column: Int)
    }

    /// One group's loss: reads the group's `rows` outputs (rows × outputWidth) and targets
    /// (rows × targetWidth), writes dLoss/dOutput for each of its rows to `gradient` (rows ×
    /// outputWidth) and returns the group's loss.
    typealias GroupLoss = @Sendable (_ output: UnsafePointer<Float>, _ target: UnsafePointer<Float>, _ rows: Int,
                                     _ outputWidth: Int, _ targetWidth: Int, _ gradient: UnsafeMutablePointer<Float>) -> Float

    /// Trains a copy of `start` (a fresh `TinyNet(sizes:seed:)` or the current net, to
    /// continue from it). Nil when there are fewer than 2 rows, the widths don't fit the
    /// net, or the result isn't finite.
    static func train(_ start: TinyNet, on samples: Samples, loss: @escaping Loss, options: Options = Options()) -> Result? {
        train(start, on: samples, objective: .rows(loss), options: options)
    }

    static func train(_ start: TinyNet, on samples: Samples, objective: Objective, options: Options = Options()) -> Result? {
        guard samples.rows >= 2, samples.inputWidth == start.inputCount, options.batchSize > 0 else { return nil }
        let holdout = holdout(of: samples, objective: objective)
        let trainRows = holdout.lowerBound
        guard trainRows > 0, !holdout.isEmpty else { return nil }
        // Units shuffled and batched: single rows, or whole groups.
        let units = Self.units(of: samples, rows: 0..<trainRows, objective: objective)
        let recency = units.indices.map { index in
            options.oldestWeight + (1 - options.oldestWeight) * Float(index) / Float(max(1, units.count - 1))
        }
        let largest = units.map(\.count).max() ?? 1
        let batchSize = max(min(options.batchSize, trainRows), largest)
        let outputs = start.outputCount
        let tape = TinyNet.Tape(sizes: start.sizes, maxRows: batchSize)
        let count = start.parameterCount
        let gradient = UnsafeMutablePointer<Float>.allocate(capacity: count)
        let dOutput = UnsafeMutablePointer<Float>.allocate(capacity: batchSize * outputs)
        let targets = UnsafeMutablePointer<Float>.allocate(capacity: batchSize * samples.targetWidth)
        // Adam's two running averages, and the weight decay of each parameter.
        let m = UnsafeMutablePointer<Float>.allocate(capacity: count)
        let v = UnsafeMutablePointer<Float>.allocate(capacity: count)
        let decay = UnsafeMutablePointer<Float>.allocate(capacity: count)
        for buffer in [m, v, decay] { buffer.initialize(repeating: 0, count: count) }
        defer { for buffer in [gradient, dOutput, targets, m, v, decay] { buffer.deallocate() } }

        // Weight decay applies to weights only: a 1/0 mask in parameter order.
        var offset = 0
        for (fanIn, fanOut) in zip(start.sizes, start.sizes.dropFirst()) {
            for i in offset..<(offset + fanIn * fanOut) { decay[i] = options.weightDecay }
            offset += fanIn * fanOut + fanOut
        }

        var net = start
        var beta1Power: Float = 1, beta2Power: Float = 1
        var random = TinyNet.Random(seed: options.seed)
        var order = Array(0..<units.count)

        let initialHoldoutLoss = meanLoss(of: start, on: samples, rows: holdout, objective: objective, options: options)
        var best = start, bestLoss = initialHoldoutLoss.isFinite ? initialHoldoutLoss : .infinity
        var epochs = 0, sinceBest = 0
        var batchRows: [Int] = []
        batchRows.reserveCapacity(batchSize)
        var batchUnits: [Range<Int>] = []

        var weights: [Float] = []
        while epochs < options.maxEpochs {
            epochs += 1
            order.shuffle(using: &random)
            var next = 0
            while next < order.count {
                weights.removeAll(keepingCapacity: true)
                // Fill a batch with whole units.
                batchRows.removeAll(keepingCapacity: true)
                batchUnits.removeAll(keepingCapacity: true)
                while next < order.count {
                    let unit = units[order[next]]
                    if !batchRows.isEmpty, batchRows.count + unit.count > batchSize { break }
                    weights.append(recency[order[next]])
                    batchUnits.append(batchRows.count..<(batchRows.count + unit.count))
                    batchRows.append(contentsOf: unit)
                    next += 1
                }
                let rows = batchRows.count
                gather(samples, batchRows[...], into: tape.inputs, targets: targets)
                let output = net.forward(rows: rows, tape: tape)
                let (batchLoss, denominator) = evaluate(objective, output: output, targets: targets, units: batchUnits,
                                                        outputs: outputs, targetWidth: samples.targetWidth,
                                                        weightColumn: options.weightColumn, weights: weights, gradient: dOutput)
                guard batchLoss.isFinite, denominator > 0 else { continue }
                net.backward(tape: tape, rows: rows, dOutput: dOutput, gradient: gradient)

                let scale = 1 / denominator
                let squared = net.withMutableParameters { p in
                    decayedGradient(gradient, parameters: p.baseAddress!, decay: decay, scale: scale, count: count)
                }
                let norm = squared.squareRoot()
                guard norm.isFinite else { continue }
                let clip = norm > options.maxGradientNorm ? options.maxGradientNorm / norm : 1

                beta1Power *= options.beta1
                beta2Power *= options.beta2
                let stepSize = options.learningRate * (1 - beta2Power).squareRoot() / (1 - beta1Power)
                net.withMutableParameters { p in
                    adamStep(p.baseAddress!, gradient: gradient, m: m, v: v, clip: clip, stepSize: stepSize, options: options, count: count)
                }
            }
            let holdoutLoss = meanLoss(of: net, on: samples, rows: holdout, objective: objective, options: options)
            if holdoutLoss < bestLoss, net.isFinite {
                best = net
                bestLoss = holdoutLoss
                sinceBest = 0
            } else {
                sinceBest += 1
                if sinceBest >= options.patience { break }
            }
        }
        guard best.isFinite, bestLoss.isFinite else { return nil }
        let trainLoss = meanLoss(of: best, on: samples, rows: 0..<trainRows, objective: objective, options: options)
        return Result(net: best, trainLoss: trainLoss, holdoutLoss: bestLoss,
                      initialHoldoutLoss: initialHoldoutLoss, epochs: epochs, holdout: holdout)
    }

    /// The holdout of `samples` for `objective`: the newest 10 % of the rows, its start moved
    /// forward to a group boundary for `.groups` (empty when one group fills the newest 10 %).
    static func holdout(of samples: Samples, objective: Objective) -> Range<Int> {
        let plain = samples.holdout
        guard case .groups(_, let column) = objective else { return plain }
        var start = plain.lowerBound
        samples.values.withUnsafeBufferPointer { values in
            func group(_ row: Int) -> Float { values[row * samples.width + samples.inputWidth + column] }
            while start > 0, start < samples.rows, group(start) == group(start - 1) { start += 1 }
        }
        return start..<samples.rows
    }

    /// `rows` split into training units: one row each, or the groups (a group cut by the
    /// range's start is left out).
    static func units(of samples: Samples, rows: Range<Int>, objective: Objective) -> [Range<Int>] {
        guard case .groups(_, let column) = objective else { return rows.map { $0..<($0 + 1) } }
        var units: [Range<Int>] = []
        samples.values.withUnsafeBufferPointer { values in
            func group(_ row: Int) -> Float { values[row * samples.width + samples.inputWidth + column] }
            var row = rows.lowerBound
            if row > 0 { while row < rows.upperBound, group(row) == group(rows.lowerBound - 1) { row += 1 } }
            while row < rows.upperBound {
                let id = group(row)
                var end = row + 1
                while end < rows.upperBound, group(end) == id { end += 1 }
                units.append(row..<end)
                row = end
            }
        }
        return units
    }

    /// The loss of one batch (`units`: row ranges within it) and what it is averaged over
    /// (weighted rows, or groups); writes dLoss/dOutput, already weighted, to `gradient`.
    private static func evaluate(_ objective: Objective, output: UnsafePointer<Float>, targets: UnsafePointer<Float>,
                                 units: [Range<Int>], outputs: Int, targetWidth: Int, weightColumn: Int?,
                                 weights: [Float]? = nil, gradient: UnsafeMutablePointer<Float>) -> (loss: Float, denominator: Float) {
        var total: Float = 0, denominator: Float = 0
        for (i, unit) in units.enumerated() {
            let first = unit.lowerBound
            let weight = (weightColumn.map { max(0, targets[first * targetWidth + $0]) } ?? 1) * (weights?[i] ?? 1)
            let loss: Float
            switch objective {
            case .rows(let rowLoss):
                loss = rowLoss(output + first * outputs, targets + first * targetWidth, gradient + first * outputs)
            case .groups(let groupLoss, _):
                loss = groupLoss(output + first * outputs, targets + first * targetWidth, unit.count, outputs, targetWidth,
                                 gradient + first * outputs)
            }
            if weight != 1 {
                for i in (first * outputs)..<(unit.upperBound * outputs) { gradient[i] *= weight }
            }
            total += weight * loss
            denominator += weight
        }
        return (total, denominator)
    }

    /// Mean per-row loss of `net` on `rows` of `samples`; +∞ when any row's loss isn't finite
    /// (or `rows` is empty).
    static func meanLoss(of net: TinyNet, on samples: Samples, rows: Range<Int>, loss: @escaping Loss) -> Float {
        meanLoss(of: net, on: samples, rows: rows, objective: .rows(loss))
    }

    /// Mean loss of `net` on `rows` for `objective` (per weighted row, or per group); +∞ when
    /// it isn't finite or there is nothing to average.
    static func meanLoss(of net: TinyNet, on samples: Samples, rows: Range<Int>, objective: Objective,
                         options: Options = Options()) -> Float {
        guard !rows.isEmpty, samples.inputWidth == net.inputCount else { return .infinity }
        let units = units(of: samples, rows: rows, objective: objective)
        guard let largest = units.map(\.count).max() else { return .infinity }
        let outputs = net.outputCount
        let chunk = min(rows.count, max(256, largest))
        let tape = TinyNet.Tape(sizes: net.sizes, maxRows: chunk)
        let targets = UnsafeMutablePointer<Float>.allocate(capacity: chunk * samples.targetWidth)
        let gradient = UnsafeMutablePointer<Float>.allocate(capacity: chunk * outputs)
        defer { targets.deallocate(); gradient.deallocate() }
        var sum: Double = 0, weights: Double = 0
        var index = 0
        var batchRows: [Int] = []
        var batchUnits: [Range<Int>] = []
        while index < units.count {
            batchRows.removeAll(keepingCapacity: true)
            batchUnits.removeAll(keepingCapacity: true)
            while index < units.count, batchRows.isEmpty || batchRows.count + units[index].count <= chunk {
                batchUnits.append(batchRows.count..<(batchRows.count + units[index].count))
                batchRows.append(contentsOf: units[index])
                index += 1
            }
            gather(samples, batchRows[...], into: tape.inputs, targets: targets)
            let output = net.forward(rows: batchRows.count, tape: tape)
            let (loss, denominator) = evaluate(objective, output: output, targets: targets, units: batchUnits, outputs: outputs,
                                               targetWidth: samples.targetWidth, weightColumn: options.weightColumn, gradient: gradient)
            sum += Double(loss)
            weights += Double(denominator)
        }
        guard weights > 0 else { return .infinity }
        let mean = Float(sum / weights)
        return mean.isFinite ? mean : .infinity
    }

    /// The net's raw outputs for `rows` of `samples`, row-major (rows.count × outputCount):
    /// what a caller calibrates thresholds and computes holdout metrics on.
    static func outputs(of net: TinyNet, on samples: Samples, rows: Range<Int>) -> [Float] {
        guard samples.inputWidth == net.inputCount else { return [] }
        var result: [Float] = []
        result.reserveCapacity(rows.count * net.outputCount)
        forEachChunk(of: net, on: samples, rows: rows) { output, _, count in
            result.append(contentsOf: UnsafeBufferPointer(start: output, count: count * net.outputCount))
        }
        return result
    }

    /// Never regress: the candidate replaces the current net only when its loss on the same
    /// rows is no worse (a relative 1e-6 allows for rounding).
    static func isNoWorse(candidateLoss: Float, currentLoss: Float) -> Bool {
        guard candidateLoss.isFinite else { return false }
        guard currentLoss.isFinite else { return true }
        return candidateLoss <= currentLoss + 1e-6 * max(1, abs(currentLoss))
    }

    /// Should the trained candidate replace `current`? Compares both on the candidate's
    /// holdout. True when there is no current net or it has another shape.
    static func shouldAdopt(_ candidate: Result, over current: TinyNet?, samples: Samples, loss: @escaping Loss) -> Bool {
        shouldAdopt(candidate, over: current, samples: samples, objective: .rows(loss))
    }

    static func shouldAdopt(_ candidate: Result, over current: TinyNet?, samples: Samples, objective: Objective,
                            options: Options = Options()) -> Bool {
        guard let current, current.sizes == candidate.net.sizes else { return true }
        let currentLoss = meanLoss(of: current, on: samples, rows: candidate.holdout, objective: objective, options: options)
        return isNoWorse(candidateLoss: candidate.holdoutLoss, currentLoss: currentLoss)
    }

    // MARK: Calibration

    /// Platt scaling: a and b such that σ(a·score + b) best fits `labels` (log loss), fitted by
    /// Newton steps (halved until they help: a full step from a saturated score can land far
    /// away and never come back) with a prior toward (1, 0) worth `prior` samples, so a handful
    /// of samples can't swing it.
    /// Turns a net's raw logit into a probability that is right as often as it says.
    static func platt(scores: [Float], labels: [Bool], prior: Double = 20) -> (a: Float, b: Float) {
        guard scores.count == labels.count, !scores.isEmpty else { return (1, 0) }
        var a = 1.0, b = 0.0
        func loss(_ a: Double, _ b: Double) -> Double {
            var sum = prior * 0.5 * ((a - 1) * (a - 1) + b * b)
            for (s, y) in zip(scores, labels) {
                let z = a * Double(s) + b
                sum += max(z, 0) - (y ? z : 0) + Foundation.log1p(Foundation.exp(-abs(z)))
            }
            return sum
        }
        var current = loss(a, b)
        for _ in 0..<50 {
            // Gradient and Hessian of mean log loss + prior·½((a−1)² + b²)/n.
            let n = Double(scores.count)
            var ga = prior * (a - 1) / n, gb = prior * b / n
            var haa = prior / n, hab = 0.0, hbb = prior / n
            for (s, y) in zip(scores, labels) {
                let x = Double(s)
                let p = 1 / (1 + Foundation.exp(-(a * x + b)))
                let d = p - (y ? 1 : 0)
                let w = max(p * (1 - p), 1e-9)
                ga += d * x / n; gb += d / n
                haa += w * x * x / n; hab += w * x / n; hbb += w / n
            }
            let det = haa * hbb - hab * hab
            guard det.isFinite, abs(det) > 1e-12 else { break }
            let da = (hbb * ga - hab * gb) / det, db = (haa * gb - hab * ga) / det
            guard da.isFinite, db.isFinite else { break }
            var step = 1.0, next = loss(a - da, b - db)
            while !(next <= current), step > 1e-6 { step /= 2; next = loss(a - step * da, b - step * db) }
            guard next <= current else { break }
            a -= step * da; b -= step * db
            current = next
            if step * (abs(da) + abs(db)) < 1e-7 { break }
        }
        return (Float(a), Float(b))
    }

    /// Expected calibration error of probabilities against labels, in `bins` equal-width bins.
    static func calibrationError(_ probabilities: [Float], labels: [Bool], bins: Int = 10) -> Float {
        guard probabilities.count == labels.count, !probabilities.isEmpty else { return 0 }
        var count = [Int](repeating: 0, count: bins), sumP = [Float](repeating: 0, count: bins), hits = [Float](repeating: 0, count: bins)
        for (p, y) in zip(probabilities, labels) {
            let bin = min(bins - 1, max(0, Int(p * Float(bins))))
            count[bin] += 1; sumP[bin] += p; hits[bin] += y ? 1 : 0
        }
        var error: Float = 0
        for bin in 0..<bins where count[bin] > 0 {
            error += abs(sumP[bin] - hits[bin]) / Float(probabilities.count)
        }
        return error
    }

    // MARK: Losses

    /// Binary cross-entropy on a logit (Net A). Output [logit z], target [label y in 0…1]:
    /// loss = softplus(z) − y·z (stable for any z), dLoss/dz = σ(z) − y.
    static let binaryCrossEntropy: Loss = { output, target, gradient in
        let (loss, dz) = bce(logit: output[0], label: target[0])
        gradient[0] = dz
        return loss
    }

    /// Net B's layout and loss limits.
    enum Landing {
        /// Output indices.
        static let mu = 0, logSigma = 1, gate = 2
        /// Target indices: ended on a tab (0 or 1), landing position along the strip (0…1).
        static let ended = 0, position = 1
        /// log σ is clamped here inside the loss: σ from 0.0025 to 2.7 strip lengths. Outside
        /// the range only a gradient pointing back into it passes, so it can't get stuck.
        static let logSigmaRange: ClosedRange<Float> = -6...1
    }

    /// Net B: BCE(gate logit, ended) + ended · Laplace NLL(position | μ, σ), the NLL being
    /// log σ + √2·|position − μ|/σ + ½ log 2 (|x| rounded within 0.001 of 0). It grows with the
    /// distance the net is judged by, so a few far landings don't pull every guess. Output [μ, log σ, gate logit], target
    /// [ended on a tab 0/1, position 0…1]. Not ended on a tab: no gradient into μ or log σ.
    static let landingLoss: Loss = { output, target, gradient in
        let ended = target[Landing.ended]
        let (gateLoss, dGate) = bce(logit: output[Landing.gate], label: ended)
        gradient[Landing.gate] = dGate
        guard ended > 0 else {
            gradient[Landing.mu] = 0
            gradient[Landing.logSigma] = 0
            return gateLoss
        }
        let rawLogSigma = output[Landing.logSigma]
        let logSigma = min(max(rawLogSigma, Landing.logSigmaRange.lowerBound), Landing.logSigmaRange.upperBound)
        let sigma = Foundation.exp(logSigma)
        let r = target[Landing.position] - output[Landing.mu]
        let distance = (r * r + 0.001 * 0.001).squareRoot()
        let scaled = Float(2).squareRoot() * distance / sigma
        let nll = logSigma + scaled + 0.346_573_6 // ½ log 2
        gradient[Landing.mu] = ended * (-scaled * r / (distance * distance))
        var dLogSigma = ended * (1 - scaled)
        if rawLogSigma < Landing.logSigmaRange.lowerBound, dLogSigma > 0 { dLogSigma = 0 }
        if rawLogSigma > Landing.logSigmaRange.upperBound, dLogSigma < 0 { dLogSigma = 0 }
        gradient[Landing.logSigma] = dLogSigma
        return gateLoss + ended * nll
    }

    /// Listwise loss over a group (one address-bar snapshot, the links on screen at one moment):
    /// the rows' first outputs are logits of a softmax over the group's rows, plus, with
    /// `none`, an implicit "none of them" option with logit 0. That anchor makes the logits
    /// absolute: P(row i) = e^zᵢ / (1 + Σ e^zⱼ), and a group with no positive label teaches
    /// "nothing here gets picked". Target column `label` holds each row's label (0…1); the
    /// target distribution is the labels normalised (to "none" when they are all 0).
    /// loss = −Σ qᵢ log pᵢ, dLoss/dzᵢ = pᵢ − qᵢ.
    static func softmaxGroup(label: Int, none: Bool) -> GroupLoss {
        { output, target, rows, outputWidth, targetWidth, gradient in
            var top: Float = none ? 0 : -.infinity
            var labelSum: Float = 0
            for row in 0..<rows {
                top = max(top, output[row * outputWidth])
                labelSum += max(0, target[row * targetWidth + label])
            }
            guard top.isFinite else { return .nan }
            var sum: Float = none ? Foundation.exp(-top) : 0
            for row in 0..<rows { sum += Foundation.exp(output[row * outputWidth] - top) }
            let logSum = top + Foundation.log(sum)
            var loss: Float = 0
            let noneTarget: Float = labelSum > 0 ? 0 : 1
            guard labelSum > 0 || none else {
                for row in 0..<rows { for o in 0..<outputWidth { gradient[row * outputWidth + o] = 0 } }
                return 0
            }
            for row in 0..<rows {
                let z = output[row * outputWidth]
                let p = Foundation.exp(z - logSum)
                let q = labelSum > 0 ? max(0, target[row * targetWidth + label]) / labelSum : 0
                if q > 0 { loss -= q * (z - logSum) }
                gradient[row * outputWidth] = p - q
                for o in 1..<max(1, outputWidth) { gradient[row * outputWidth + o] = 0 }
            }
            if noneTarget > 0 { loss -= 0 - logSum }
            return loss
        }
    }

    /// Softmax cross-entropy over a row's `width` outputs (a multi-class net such as Net D:
    /// one logit per class). Target column 0 holds the true class index (as a Float); a
    /// negative index is "no class": the row adds no loss and no gradient.
    static func softmaxClass(width: Int) -> Loss {
        { output, target, gradient in
            let label = Int(target[0])
            var top = -Float.infinity
            for i in 0..<width { top = max(top, output[i]) }
            guard label >= 0, label < width, top.isFinite else {
                for i in 0..<width { gradient[i] = 0 }
                return 0
            }
            var sum: Float = 0
            for i in 0..<width { sum += Foundation.exp(output[i] - top) }
            let logSum = top + Foundation.log(sum)
            for i in 0..<width { gradient[i] = Foundation.exp(output[i] - logSum) - (i == label ? 1 : 0) }
            return logSum - output[label]
        }
    }

    // MARK: Helpers

    /// gradient ← gradient · scale + decay · parameters; returns the sum of its squares. Eight
    /// floats at a time (at -Osize the compiler leaves the plain loop scalar), with the same
    /// arithmetic per element as the plain loop.
    private static func decayedGradient(_ gradient: UnsafeMutablePointer<Float>, parameters: UnsafePointer<Float>,
                                        decay: UnsafePointer<Float>, scale: Float, count: Int) -> Float {
        var sum: Float = 0
        let whole = count & ~7
        for i in stride(from: 0, to: whole, by: 8) {
            let g = load(gradient + i) * scale + load(decay + i) * load(parameters + i)
            store(g, gradient + i)
            let squares = g * g
            for lane in 0..<8 { sum += squares[lane] }   // in order: the same sum, so the same net, to the last bit
        }
        for i in whole..<count {
            gradient[i] = gradient[i] * scale + decay[i] * parameters[i]
            sum += gradient[i] * gradient[i]
        }
        return sum
    }

    /// One Adam update of every parameter (see `decayedGradient`).
    private static func adamStep(_ p: UnsafeMutablePointer<Float>, gradient: UnsafePointer<Float>, m: UnsafeMutablePointer<Float>,
                                 v: UnsafeMutablePointer<Float>, clip: Float, stepSize: Float, options: Options, count: Int) {
        let b1 = options.beta1, b2 = options.beta2, eps = options.epsilon
        let whole = count & ~7
        for i in stride(from: 0, to: whole, by: 8) {
            let g = load(gradient + i) * clip
            let mi = b1 * load(m + i) + (1 - b1) * g
            let vi = b2 * load(v + i) + (1 - b2) * g * g
            store(mi, m + i)
            store(vi, v + i)
            store(load(p + i) - stepSize * mi / (vi.squareRoot() + eps), p + i)
        }
        for i in whole..<count {
            let g = gradient[i] * clip
            m[i] = b1 * m[i] + (1 - b1) * g
            v[i] = b2 * v[i] + (1 - b2) * g * g
            p[i] -= stepSize * m[i] / (v[i].squareRoot() + eps)
        }
    }

    @inline(__always)
    private static func load(_ p: UnsafePointer<Float>) -> SIMD8<Float> {
        UnsafeRawPointer(p).loadUnaligned(as: SIMD8<Float>.self)
    }

    @inline(__always)
    private static func store(_ value: SIMD8<Float>, _ p: UnsafeMutablePointer<Float>) {
        UnsafeMutableRawPointer(p).storeBytes(of: value, as: SIMD8<Float>.self)
    }

    private static func bce(logit z: Float, label y: Float) -> (loss: Float, dLogit: Float) {
        let softplus = max(z, 0) + Foundation.log1p(Foundation.exp(-abs(z)))
        return (softplus - y * z, TinyNet.sigmoid(z) - y)
    }

    /// Copies the given rows' inputs and targets into contiguous batch buffers.
    private static func gather(_ samples: Samples, _ rows: ArraySlice<Int>, into inputs: UnsafeMutablePointer<Float>, targets: UnsafeMutablePointer<Float>) {
        samples.values.withUnsafeBufferPointer { values in
            let base = values.baseAddress!
            for (i, row) in rows.enumerated() {
                let source = base + row * samples.width
                (inputs + i * samples.inputWidth).update(from: source, count: samples.inputWidth)
                (targets + i * samples.targetWidth).update(from: source + samples.inputWidth, count: samples.targetWidth)
            }
        }
    }

    /// Forward passes over `rows` in chunks of 256: body(outputs, targets, rowsInChunk).
    private static func forEachChunk(of net: TinyNet, on samples: Samples, rows: Range<Int>,
                                     _ body: (UnsafePointer<Float>, UnsafePointer<Float>, Int) -> Void) {
        let chunk = min(256, max(1, rows.count))
        let tape = TinyNet.Tape(sizes: net.sizes, maxRows: chunk)
        let targets = UnsafeMutablePointer<Float>.allocate(capacity: chunk * samples.targetWidth)
        defer { targets.deallocate() }
        for start in stride(from: rows.lowerBound, to: rows.upperBound, by: chunk) {
            let count = min(chunk, rows.upperBound - start)
            gather(samples, ArraySlice(start..<(start + count)), into: tape.inputs, targets: targets)
            body(net.forward(rows: count, tape: tape), targets, count)
        }
    }
}

extension Trainer {
    /// Measure the last deployed weights on new examples before they teach anything.
    /// The ordinary fit stays separate so its validation rows never train its own weights.
    struct Feedback {
        var samples: Samples
        let objective: Objective
        let options: Options
        private(set) var fresh: Range<Int>
        let consolidate: Bool
        private var stats: [String: Float]
        private let started = DispatchTime.now().uptimeNanoseconds

        static func due(newRows: Int, extras: [String: Float]) -> Bool {
            (extras["onlineSteps"] ?? 0) >= 31 || newRows > 256
        }

        // An online step needs at most 256 fresh rows and 256 earlier rows for replay.
        static func rowLimit(newRows: Int, current: TinyNet?, extras: [String: Float]) -> Int {
            current == nil || due(newRows: newRows, extras: extras) ? .max : 512
        }

        static func read(_ store: SampleStore, previous: Int, current: TinyNet?, extras: [String: Float])
            -> ((rows: Int, values: [Float]), Int) {
            let total = store.totalAppended
            let limit = rowLimit(newRows: total - previous, current: current, extras: extras)
            return (store.readAll(limit: limit), total)
        }

        init(_ samples: Samples, newRows: Int, current: TinyNet?, extras: [String: Float],
             objective: Objective, weight: Int? = nil) {
            self.samples = samples
            self.objective = objective
            var options = Options()
            options.weightColumn = weight
            self.options = options
            let start = samples.rows - min(samples.rows, max(0, newRows))
            fresh = (current == nil ? samples.rows : start)..<samples.rows
            stats = extras.filter { $0.key.hasPrefix("online") }
            consolidate = current == nil || Self.due(newRows: newRows, extras: extras)
            guard let current, !fresh.isEmpty else { return }
            let loss = meanLoss(of: current, on: samples, rows: fresh, objective: objective, options: options)
            guard loss.isFinite else { return }
            stats["onlineLossSum", default: 0] += loss
            // A short running average makes changes visible between daily reports.
            stats["onlineRecentLoss"] = (stats["onlineRecentLoss"] ?? loss) * 0.94 + loss * 0.06
            stats["onlineScored", default: 0] += 1
            stats["onlineRows", default: 0] += Float(fresh.count)
            let outputs = Trainer.outputs(of: current, on: samples, rows: fresh)
            for unit in units(of: samples, rows: fresh, objective: objective) {
                let t = unit.lowerBound * samples.width + samples.inputWidth
                let offset = (unit.lowerBound - start) * current.outputCount
                switch objective {
                case .groups:
                    guard let chosen = unit.first(where: { samples.values[$0 * samples.width + samples.inputWidth] == 1 }) else {
                        stats["onlineNone", default: 0] += 1
                        continue
                    }
                    let score = outputs[chosen - start]
                    let ahead = unit.filter { outputs[$0 - start] > score || (outputs[$0 - start] == score && $0 < chosen) }
                    stats["onlineRank\(min(6, ahead.count + 1))", default: 0] += 1
                case .rows where current.outputCount == 3:
                    if samples.values[t] == 1 {
                        stats["onlineLandings", default: 0] += 1
                        stats["onlineError", default: 0] += abs(outputs[offset] - samples.values[t + 1])
                    } else { stats["onlineNone", default: 0] += 1 }
                case .rows:
                    let label = TinyNet.count(samples.values[t])
                    guard label < current.outputCount else { continue }
                    let score = outputs[offset + label]
                    let ahead = (0..<current.outputCount).filter { outputs[offset + $0] > score }
                    stats["onlineRank\(min(6, ahead.count + 1))", default: 0] += 1
                }
            }
        }

        mutating func includeFrom(_ row: Int) {
            fresh = min(fresh.lowerBound, row)..<samples.rows
        }

        // A separate local checkpoint keeps online examples out of the next fit's validation set.
        func checkpoint(_ url: URL, schema: UInt32, sizes: [Int]) -> TinyNet? {
            TinyNet.load(contentsOf: url.appendingPathExtension("base"), schemaVersion: schema, sizes: sizes)?.net
        }

        func saveCheckpoint(_ net: TinyNet, to url: URL, schema: UInt32) {
            guard consolidate else { return }
            try? net.write(to: url.appendingPathExtension("base"), schemaVersion: schema, sampleCount: UInt64(samples.rows))
        }

        /// One clipped gradient step per small batch. Keep whole lists together. Mix in
        /// four recent examples and four hard ones so one surprise cannot erase a habit.
        mutating func update(_ start: TinyNet, extras: inout [String: Float]) -> TinyNet {
            var net = start
            let validation = holdout(of: samples, objective: objective)
            // Search pretraining can put every real list into validation, even the first one.
            let range = consolidate ? min(validation.lowerBound, fresh.lowerBound)..<samples.rows : fresh
            let incoming = units(of: samples, rows: range, objective: objective)
            if !consolidate && incoming.isEmpty {
                extras.merge(stats) { _, value in value }
                return net
            }
            let history = units(of: samples, rows: max(0, range.lowerBound - 256)..<range.lowerBound, objective: objective)
            let candidates = Array(history.suffix(20).dropLast(4))
            let errors: [(Range<Int>, Float)]
            if let maxRows = candidates.map(\.count).max(), maxRows > 0, samples.inputWidth == start.inputCount {
                let outputs = start.outputCount
                let tape = TinyNet.Tape(sizes: start.sizes, maxRows: maxRows)
                let targets = UnsafeMutablePointer<Float>.allocate(capacity: maxRows * samples.targetWidth)
                let gradient = UnsafeMutablePointer<Float>.allocate(capacity: maxRows * outputs)
                defer { targets.deallocate(); gradient.deallocate() }
                var batchRows: [Int] = []
                batchRows.reserveCapacity(maxRows)
                errors = candidates.map { unit in
                    batchRows.removeAll(keepingCapacity: true)
                    batchRows.append(contentsOf: unit)
                    gather(samples, batchRows[...], into: tape.inputs, targets: targets)
                    let output = start.forward(rows: unit.count, tape: tape)
                    let (loss, denom) = evaluate(objective, output: output, targets: targets, units: [0..<unit.count],
                                                 outputs: outputs, targetWidth: samples.targetWidth,
                                                 weightColumn: options.weightColumn, gradient: gradient)
                    let mean: Float = denom > 0 && loss.isFinite ? Float(loss / denom) : .infinity
                    return (unit, mean)
                }
            } else {
                errors = []
            }
            let replay = Array(history.suffix(4)) + errors.sorted { $0.1 > $1.1 }.prefix(4).map { $0.0 }
            for index in stride(from: 0, to: incoming.count, by: 16) {
                let batch = Array(incoming[index...].prefix(16))
                let rows = batch.first!.lowerBound..<batch.last!.upperBound
                let before = meanLoss(of: net, on: samples, rows: rows, objective: objective, options: options)
                let candidate = step(net, batch: batch, replay: replay)
                let after = meanLoss(of: candidate, on: samples, rows: rows, objective: objective, options: options)
                if candidate.isFinite, after.isFinite, after < before {
                    net = candidate
                    stats["onlineAccepted", default: 0] += 1
                } else { stats["onlineSkipped", default: 0] += 1 }
                stats["onlineReplay", default: 0] += Float(replay.count)
            }
            if consolidate { stats["onlineFits", default: 0] += 1 }
            stats["onlineSteps"] = consolidate ? 0 : (stats["onlineSteps"] ?? 0) + 1
            stats["onlineMS", default: 0] += Float(DispatchTime.now().uptimeNanoseconds - started) / 1e6
            extras.merge(stats) { _, value in value }
            return net
        }

        private func step(_ net: TinyNet, batch: [Range<Int>], replay: [Range<Int>]) -> TinyNet {
            var rows = [Int](), groups = [Range<Int>]()
            for group in batch + replay {
                groups.append(rows.count..<(rows.count + group.count))
                rows.append(contentsOf: group)
            }
            let tape = TinyNet.Tape(sizes: net.sizes, maxRows: rows.count)
            let targets = UnsafeMutablePointer<Float>.allocate(capacity: rows.count * samples.targetWidth)
            let delta = UnsafeMutablePointer<Float>.allocate(capacity: rows.count * net.outputCount)
            let gradient = UnsafeMutablePointer<Float>.allocate(capacity: net.parameterCount)
            defer { targets.deallocate(); delta.deallocate(); gradient.deallocate() }
            gather(samples, rows[...], into: tape.inputs, targets: targets)
            let output = net.forward(rows: rows.count, tape: tape)
            // For a wrong guess softmax already pushes down in proportion to its confidence.
            // Allocate a quarter of the batch weight to replay, independent of list lengths.
            let raw = groups.map { group in
                options.weightColumn.map { max(0, targets[group.lowerBound * samples.targetWidth + $0]) } ?? 1
            }
            let recent = raw.prefix(batch.count).reduce(0, +)
            let old = raw.dropFirst(batch.count).reduce(0, +)
            let weights = Array(repeating: Float(1), count: batch.count)
                + Array(repeating: old > 0 ? recent / (3 * old) : 0, count: replay.count)
            let (loss, denominator) = evaluate(objective, output: output, targets: targets, units: groups,
                outputs: net.outputCount, targetWidth: samples.targetWidth, weightColumn: options.weightColumn,
                weights: weights, gradient: delta)
            guard loss.isFinite, denominator > 0 else { return net }
            net.backward(tape: tape, rows: rows.count, dOutput: delta, gradient: gradient)
            var norm: Float = 0
            for i in 0..<net.parameterCount { norm += gradient[i] * gradient[i] }
            guard norm.isFinite else { return net }
            // The Gaussian position error is scaled by inverse variance. Even a small
            // movement of these weights can shift the landing by several tabs.
            let rate: Float = net.outputCount == 3 ? 0.0005 : 0.01
            let scale = rate / max(denominator, norm.squareRoot())
            var candidate = net
            candidate.withMutableParameters { p in
                for i in p.indices { p[i] -= scale * gradient[i] }
            }
            return candidate
        }
    }
}
