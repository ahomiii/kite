import Foundation

/// What Net C learns (docs/predict-nets/link-net.md), all in `Predict.directory`, removed by
/// `Predict.forget()`:
///
/// - `links.samples`: SampleStore ring of 48,000 rows × 30 Float32 (5.8 MB full): the 26
///   features of one candidate link at one moment, then the targets [clicked 0/1, group id,
///   1 on the rows of a click's first group, weight (1; 4 for "none")]. A group = the candidates of one snapshot (≤ 8
///   rows, contiguous); a click posts up to 4 groups (its last snapshots before the button went
///   down), a rest without a click sometimes one with no row clicked ("none"). No URL, no text,
///   no key of any kind: nothing in the file says which page or link a row was.
/// - `links.net`: Net C (TinyNet file, schema 1, 26 → 32 → 16 → 1, 1,409 parameters). Extras:
///   `takeover` (1: the pages predict with it), Platt `a`, `b`, `theta`, `clicks`, holdout
///   top-1 of the net and of the baseline, `trainedAt`.
///
/// Train in the background on each qualifying click, coalescing while busy. The
/// incumbent and challenger are compared on the same recent, pre-hover snapshots.
enum LinkNetModel {
    static let schemaVersion: UInt32 = 1
    static let inputWidth = LinkNetScript.featureCount
    static let sizes = [inputWidth, 32, 16, 1]
    static let targetWidth = 4
    static let width = inputWidth + targetWidth
    static let capacity = 48_000
    enum Target { static let clicked = 0, group = 1, firstOfClick = 2, weight = 3 }
    /// A "none" group stands for 4: the page sends every 2nd rest, 2 snapshots of the ~4 a
    /// movement's last second has (a click sends all of them, up to 4).
    static let noneWeight: Float = 4
    /// Feature columns the verdict reads.
    static let baselineColumn = 25

    /// Take-over: the net's top-1 on the holdout (the user's newest clicks, never trained on)
    /// strictly above the baseline's on the same click groups. No minimum count (the owner's
    /// rule, Dec 11; it was 200 clicks and 10 in the holdout).
    /// Training: after every click (the owner's rule, Dec 11; it was 10, 3 s after the last).
    static let clicksPerTraining = 1
    static let minRowsAtStart = 40
    /// θ: the lowest calibrated probability whose holdout precision (top-1 right) is ≥ 50 %
    /// with ≥ 10 groups above it. Diagnostic only. Live admission uses the common tiers.
    static let precisionTarget: Float = 0.5
    /// The top guess acts at once (the owner's rule, Dec 11; it was 3 decisions over 40 ms).
    static let streak = 1
    static let streakMs = 0

    static let netFile = "links.net"
    static let samplesFile = "links.samples"

    static var objective: Trainer.Objective { .groups(Trainer.softmaxGroup(label: Target.clicked, none: true), column: Target.group) }
    static var options: Trainer.Options {
        var options = Trainer.Options()
        options.weightColumn = Target.weight
        options.oldestWeight = 0.5
        return options
    }

    struct Verdict: Sendable {
        var takeover = false
        var a: Float = 1, b: Float = 0, theta: Float = 0.95
        var clicks = 0
        var holdoutClicks = 0, holdoutGroups = 0
        var netTop1: Float = 0, baselineTop1: Float = 0
        var adopted = false

        var extras: [String: Float] {
            ["takeover": takeover ? 1 : 0, "a": a, "b": b, "theta": theta, "clicks": Float(clicks),
             "holdoutClicks": Float(holdoutClicks), "netTop1": netTop1, "baselineTop1": baselineTop1]
        }

        init() {}
        init(extras: [String: Float]) {
            takeover = extras["takeover"] == 1
            a = extras["a"] ?? 1; b = extras["b"] ?? 0; theta = extras["theta"] ?? 0.95
            clicks = TinyNet.count(extras["clicks"]); holdoutClicks = TinyNet.count(extras["holdoutClicks"])
            netTop1 = extras["netTop1"] ?? 0; baselineTop1 = extras["baselineTop1"] ?? 0
        }
    }

    /// Warm-start from the saved model, using a seed on the first run. Train on everything but the
    /// holdout. Recalibrate the winner on the same recent groups even when the weights stay.
    static func train(values: [Float], rows: Int, current: TinyNet?, seed: UInt64 = 0x4C49_4E4B) -> (net: TinyNet, verdict: Verdict)? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard rows >= 2, values.count == rows * width else { return nil }
        // Older stores include clicks after the pointer entered the link. Distance is
        // zero on those rows. Remove the whole snapshot, preserving all other labels.
        let original = Trainer.Samples(values: values, rows: rows, inputWidth: inputWidth, targetWidth: targetWidth)
        var beforeHover: [Float] = []
        var firstOfClick = false
        beforeHover.reserveCapacity(values.count)
        for group in Trainer.units(of: original, rows: 0..<rows, objective: objective) {
            if values[group.lowerBound * width + inputWidth + Target.firstOfClick] > 0 { firstOfClick = true }
            let clicked = group.first { values[$0 * width + inputWidth + Target.clicked] > 0 }
            if let clicked, values[clicked * width] == 0 { continue }
            let first = beforeHover.count
            beforeHover.append(contentsOf: values[(group.lowerBound * width)..<(group.upperBound * width)])
            if firstOfClick {
                beforeHover[first + inputWidth + Target.firstOfClick] = 1
                firstOfClick = false
            }
        }
        let samples = Trainer.Samples(values: beforeHover, rows: beforeHover.count / width, inputWidth: inputWidth, targetWidth: targetWidth)
        let clicks = countClicks(samples)
        guard clicks >= clicksPerTraining,
              let result = Trainer.train(current ?? TinyNet(sizes: sizes, seed: seed), on: samples, objective: objective, options: options) else { return nil }
        let adopted = result.net != current && Trainer.shouldAdopt(result, over: current, samples: samples, objective: objective, options: options)
        let winner = adopted ? result.net : (current ?? result.net)
        var verdict = evaluate(winner, on: samples, rows: result.holdout)
        verdict.clicks = clicks
        verdict.adopted = adopted
        return (winner, verdict)
    }

    static func countClicks(_ samples: Trainer.Samples) -> Int {
        var clicks = 0
        for unit in Trainer.units(of: samples, rows: 0..<samples.rows, objective: objective)
        where samples.values[unit.lowerBound * width + inputWidth + Target.firstOfClick] > 0 { clicks += 1 }
        return clicks
    }

    /// Per holdout group: the net's top row, its softmax probability (with "none"), whether it
    /// is the clicked row; the baseline's pick. Calibration and θ from those.
    static func evaluate(_ net: TinyNet, on samples: Trainer.Samples, rows holdout: Range<Int>) -> Verdict {
        var verdict = Verdict()
        guard !holdout.isEmpty else { return verdict }
        let outputs = Trainer.outputs(of: net, on: samples, rows: holdout)
        var scores: [Float] = [], hits: [Bool] = [], weights: [Int] = []
        var netRight = 0, baseRight = 0, clickGroups = 0
        for unit in Trainer.units(of: samples, rows: holdout, objective: objective) {
            var top = unit.lowerBound, clicked = -1, base = -1
            var zmax: Float = 0
            for row in unit {
                let z = outputs[row - holdout.lowerBound]
                if z > outputs[top - holdout.lowerBound] { top = row }
                zmax = max(zmax, z)
                if samples.values[row * width + inputWidth + Target.clicked] > 0 { clicked = row }
                if samples.values[row * width + baselineColumn] > 0 { base = row }
            }
            var sum = Foundation.exp(-zmax)
            for row in unit { sum += Foundation.exp(outputs[row - holdout.lowerBound] - zmax) }
            let p = Foundation.exp(outputs[top - holdout.lowerBound] - zmax) / sum
            let clamped = min(max(p, 1e-6), 1 - 1e-6)
            scores.append(Foundation.log(clamped / (1 - clamped)))
            hits.append(top == clicked)
            // 1 or `noneWeight` as logged; bounded, so a crafted row can neither trap the conversion
            // nor blow up the weighted lists below.
            let weight = samples.values[unit.lowerBound * width + inputWidth + Target.weight].rounded()
            weights.append(max(1, min(Int(noneWeight), TinyNet.count(weight, fallback: 1))))
            if clicked >= 0 {
                clickGroups += 1
                if top == clicked { netRight += 1 }
                if base == clicked { baseRight += 1 }
            }
        }
        verdict.holdoutGroups = scores.count
        verdict.holdoutClicks = clickGroups
        verdict.netTop1 = clickGroups > 0 ? Float(netRight) / Float(clickGroups) : 0
        verdict.baselineTop1 = clickGroups > 0 ? Float(baseRight) / Float(clickGroups) : 0
        // Weighted: a "none" group counts as the movements it stands for.
        var weightedScores: [Float] = [], weightedHits: [Bool] = []
        for (i, weight) in weights.enumerated() {
            for _ in 0..<weight { weightedScores.append(scores[i]); weightedHits.append(hits[i]) }
        }
        let (a, b) = Trainer.platt(scores: weightedScores, labels: weightedHits)
        verdict.a = a; verdict.b = b
        let calibrated = scores.map { TinyNet.sigmoid(a * $0 + b) }
        var theta: Float?
        for step in 0...13 {
            let t = 0.30 + Float(step) * 0.05
            var count = 0, right = 0, groups = 0
            for i in calibrated.indices where calibrated[i] >= t {
                count += weights[i]; groups += 1
                if hits[i] { right += weights[i] }
            }
            if groups >= 10, Float(right) / Float(count) >= precisionTarget { theta = t; break }
        }
        verdict.theta = theta ?? 0.95
        verdict.takeover = clickGroups > 0 && netRight > baseRight
        return verdict
    }

    /// The rows of one `learn` message, or nil when anything is off: ≤ 4 groups of 1…8 rows of 26
    /// finite numbers in [-2, 2], each label −1 ("none") or a row of its group.
    static func rows(of groups: [[String: Any]], click: Bool) -> [[Float]]? {
        guard !groups.isEmpty, groups.count <= 4 else { return nil }
        var out: [[Float]] = []
        for group in groups {
            guard let label = (group["label"] as? NSNumber)?.intValue, let values = group["rows"] as? [NSNumber],
                  !values.isEmpty, values.count % inputWidth == 0 else { return nil }
            let count = values.count / inputWidth
            guard count <= LinkNetScript.candidates, label >= -1, label < count, click || label == -1 else { return nil }
            var flat: [Float] = []
            flat.reserveCapacity(values.count)
            for value in values {
                let v = value.floatValue
                guard v.isFinite, abs(v) <= 2 else { return nil }
                flat.append(v)
            }
            out.append(flat)
        }
        return out
    }
}

/// The learning state on the main actor, its files on one queue.
@MainActor
final class LinkLearning {
    static let shared = LinkLearning()

    /// Quit / update handoff: drains every queued sample and net write.
    static func flushForQuit() { if shared.active { shared.flush() } }

    private let queue = DispatchQueue(label: "kite.links.samples", qos: .utility)
    private let era = Era()
    /// Writes `links.net` (only on `queue`).
    private let writer = NetWriter()
    private var store: SampleStore?
    private(set) var net: TinyNet?
    private(set) var verdict = LinkNetModel.Verdict()
    private(set) var active = false
    private(set) var trainingRunning = false
    private var trainedSampleCount = 0
    private var netExtras: [String: Float] = [:]
    private var eventsSinceTraining = 0
    private var pendingTraining: DispatchWorkItem?
    /// The page config's weights, built once per net.
    private var weights: [Float]? { didSet { weightsText = nil } }
    private var weightsText: String?
    /// The weights as a JSON array, for the pages on screen (`LinkNet.pushConfig`).
    var weightsJSON: String {
        if let weightsText { return weightsText }
        let text = "[" + (weights ?? []).map(\.description).joined(separator: ",") + "]"
        weightsText = text
        #if DEBUG
        weightsTextsMade += 1
        #endif
        return text
    }
    /// Trainings finished in this run (self-tests).
    private(set) var trainings = 0
    private var generation = 0

    #if DEBUG
    /// Self-tests: automatic trainings off, and how long after the 10th click one starts.
    var autoTrains = true
    /// How many times `weightsJSON` made the text.
    private(set) var weightsTextsMade = 0
    var debounce: TimeInterval = 0
    #else
    private let autoTrains = true
    private let debounce: TimeInterval = 0   // no wait (was 3 s)
    #endif

    /// Bumped by `forget` (read on the queue: rows labelled before it are not appended after it).
    final class Era: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var current: Int { lock.withLock { value } }
        func bump() { lock.withLock { value += 1 } }
    }

    var netURL: URL { Predict.directory.appendingPathComponent(LinkNetModel.netFile) }
    var samplesURL: URL { Predict.directory.appendingPathComponent(LinkNetModel.samplesFile) }

    private func sampleStore() -> SampleStore {
        if let store, store.url == samplesURL { return store }
        let made = SampleStore(url: samplesURL, width: LinkNetModel.width, capacity: LinkNetModel.capacity)
        store = made
        return made
    }

    // MARK: Mode

    /// Performance starts: the net is read (off the main thread); one training if enough was
    /// logged since the last.
    func activate() {
        guard !active else { return }
        active = true
        let url = netURL, store = sampleStore(), generation = generation
        queue.async {
            let saved = TinyNet.load(contentsOf: url, schemaVersion: LinkNetModel.schemaVersion, sizes: LinkNetModel.sizes)
            let total = store.totalAppended
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let learning = LinkLearning.shared
                    guard learning.active, learning.generation == generation else { return }
                    if let saved { learning.install(saved) }
                    let newRows = total >= learning.trainedSampleCount ? total - learning.trainedSampleCount : total
                    if newRows > 0, learning.autoTrains { learning.trainUnlessLowPower() }
                }
            }
        }
    }

    /// Performance ends: what was learned stays on disk, nothing in memory.
    func deactivate() {
        guard active else { return }
        active = false
        generation += 1
        queue.async { [writer] in writer.flush() }
        dropState()
    }

    func forget() {
        generation += 1
        era.bump()
        queue.sync {}   // a write already running finishes before Predict.forget deletes the files
        dropState()
    }

    private func dropState() {
        net = nil
        weights = nil
        verdict = LinkNetModel.Verdict()
        trainedSampleCount = 0
        netExtras = [:]
        eventsSinceTraining = 0
        pendingTraining?.cancel()
        pendingTraining = nil
    }

    private func install(_ saved: TinyNet.Saved) {
        net = saved.net
        verdict = LinkNetModel.Verdict(extras: saved.extras)
        trainedSampleCount = saved.samples
        netExtras = saved.extras
        weights = saved.net.parameters
    }

    /// The net has earned its place: the pages predict with it.
    var isLive: Bool { verdict.takeover && weights != nil }

    /// What the pages get: weights only once the net has earned its place.
    func pageConfig() -> [String: Any] {
        var config: [String: Any] = ["on": true, "log": true, "live": false,
                                     "streak": LinkNetModel.streak, "streakMs": LinkNetModel.streakMs]
        if isLive, let weights {
            config["live"] = true
            config["w"] = weights
            config["a"] = verdict.a
            config["b"] = verdict.b
            config["theta"] = 0.1  // report from the connection tier, Swift decides what to load
        }
        return config
    }

    // MARK: Samples

    /// A page's `learn` message: its groups appended (group ids from the store's running total,
    /// so neighbouring groups never share one).
    func log(groups: [[String: Any]], click: Bool) {
        guard active, let rows = LinkNetModel.rows(of: groups, click: click) else { return }
        let labels = groups.map { ($0["label"] as? NSNumber)?.intValue ?? -1 }
        let admitted = groups.map { ($0["loaded"] as? Bool) == true }
        let store = sampleStore(), era = era, generation = era.current
        queue.async {
            guard era.current == generation else { return }
            var flat: [Float] = []
            // A group's id is its first row's sequence number: unique, so never its neighbour's.
            var sequence = store.totalAppended
            for (index, (group, label)) in zip(rows, labels).enumerated() {
                let id = Float(sequence % 8_000_000)
                let count = group.count / LinkNetModel.inputWidth
                sequence += count
                for row in 0..<count {
                    flat.append(contentsOf: group[(row * LinkNetModel.inputWidth)..<((row + 1) * LinkNetModel.inputWidth)])
                    flat.append(row == label ? 1 : 0)
                    flat.append(id)
                    flat.append(click && index == 0 ? 1 : 0)
                    flat.append(admitted[index] ? 2 : (click ? 1 : LinkNetModel.noneWeight))
                }
            }
            store.append(rows: flat)
        }
        PreloadMetrics.feedback("links", click ? (labels.allSatisfy { $0 < 0 } ? "outside" : "clicked") : "none")
        if let index = admitted.firstIndex(of: true) {
            PreloadMetrics.feedback("links", labels[index] < 0 ? "loadedListMiss" : "loadedListChoice")
        }
        eventsSinceTraining += 1
        if eventsSinceTraining >= LinkNetModel.clicksPerTraining, autoTrains, pendingTraining == nil, !trainingRunning {
            let work = DispatchWorkItem {
                MainActor.assumeIsolated {
                    LinkLearning.shared.pendingTraining = nil
                    LinkLearning.shared.trainUnlessLowPower()
                }
            }
            pendingTraining = work
            DispatchQueue.main.asyncAfter(deadline: .now() + debounce, execute: work)
        }
    }

    /// Every queued append and net write done (self-tests, quit).
    func flush() { queue.sync { writer.flush() } }

    var rowsStored: Int { let store = sampleStore(); return queue.sync { store.count } }

    // MARK: Training

    /// The due training, or, in Low Power Mode, when it ends (the clicks are logged meanwhile).
    func trainUnlessLowPower() {
        guard Predict.mayTrain else {
            Predict.afterLowPower("links") { LinkLearning.shared.trainUnlessLowPower() }
            return
        }
        train(completion: nil)
    }

    /// Trains on a utility queue; writes the net (atomically, on the files' queue, which `forget`
    /// drains), installs it and sends it to the pages.
    func train(completion: (@MainActor (LinkNetModel.Verdict?) -> Void)?) {
        guard active, !trainingRunning else { completion?(nil); return }
        trainingRunning = true
        eventsSinceTraining = 0
        let store = sampleStore(), url = netURL, current = net
        let era = era, generation = era.current, queue = queue, writer = writer
        let previous = trainedSampleCount, prior = netExtras
        let trainedAt = Float(Date().timeIntervalSinceReferenceDate / 3600)
        DispatchQueue.global(qos: .utility).async {
            var saved: TinyNet.Saved?
            var outcome: (net: TinyNet, verdict: LinkNetModel.Verdict)?
            if era.current == generation {
                let (data, total) = queue.sync { Trainer.Feedback.read(store, previous: previous, current: current, extras: prior) }
                let samples = Trainer.Samples(values: data.values, rows: data.rows, inputWidth: LinkNetModel.inputWidth,
                                              targetWidth: LinkNetModel.targetWidth)
                var feedback = Trainer.Feedback(samples, newRows: total - previous, current: current, extras: prior,
                                                objective: LinkNetModel.objective, weight: LinkNetModel.Target.weight)
                let schema = LinkNetModel.schemaVersion
                if feedback.consolidate {
                    let base = feedback.checkpoint(url, schema: schema, sizes: LinkNetModel.sizes)
                    outcome = LinkNetModel.train(values: data.values, rows: data.rows, current: base)
                } else if let current {
                    var verdict = LinkNetModel.Verdict(extras: prior)
                    let first = LinkNetModel.inputWidth + LinkNetModel.Target.firstOfClick
                    let added = feedback.fresh.filter { data.values[$0 * LinkNetModel.width + first] > 0 }.count
                    verdict.clicks += added
                    outcome = (current, verdict)
                }
                if let outcome {
                    var extras = outcome.verdict.extras
                    let live = feedback.update(outcome.net, extras: &extras)
                    extras["trainedAt"] = trainedAt
                    queue.sync {
                        let written = writer.write(now: feedback.consolidate) { [live, extras] in
                            era.current == generation
                                && (try? live.write(to: url, schemaVersion: schema, sampleCount: UInt64(total), extras: extras)) != nil
                        }
                        guard era.current == generation, written else { return }
                        feedback.saveCheckpoint(outcome.net, to: url, schema: schema)
                        saved = TinyNet.Saved(net: live, sampleCount: UInt64(total), extras: extras)
                    }
                }
            }
            let verdict = outcome?.verdict
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let learning = LinkLearning.shared
                    learning.trainingRunning = false
                    learning.trainings += 1
                    guard era.current == generation else { completion?(nil); return }
                    if let saved, learning.active {
                        learning.install(saved)
                        LinkNet.pushConfig()
                    }
                    completion?(verdict)
                    // Clicks that came in while it ran: the next training starts now.
                    if learning.autoTrains, learning.eventsSinceTraining >= LinkNetModel.clicksPerTraining,
                       learning.pendingTraining == nil { learning.trainUnlessLowPower() }
                }
            }
        }
    }
}
