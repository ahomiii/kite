import AppKit
import CryptoKit

/// What the pointer predictor learns (docs/predictive-preload.md, "Net B", "ML core"), all
/// in `Predict.directory` and removed by `Predict.forget()`:
///
/// - `pointer.samples`: SampleStore ring of 24,000 rows, 41 Float32 each (4.0 MB full):
///   the 36 features (schema 2), then the targets [ended on a tab 0/1, position 0…1; rows that
///   didn't end on one: how many such movements each kept one stands for, 0 before Dec 30] and what
///   the take-over gate needs: the cold-start baseline's μ and σ at that point, and 1 on a
///   movement's first row (movements that ended on a tab are counted from those). A schema-1
///   file (35 wide) is replaced by an empty one at the first append (SampleStore's width check).
/// - `pointer.net`: Net B (TinyNet file, schema 3, sample count = rows ever logged at
///   training). Extras: `takeover` (1: the net decides, 0: the baseline does), the holdout
///   errors of both, the gate's mean output on tab / elsewhere rows, `gateAt` (it acts from here), `movementsOnTab`,
///   `trainedAt` (hours since 2001).
/// - `pointer.priors`: when each tab was selected (tab id → up to 16 times), for the prior.
enum PointerLearning {
    static let inputWidth = PointerMath.featureCount
    static let targetWidth = 5
    static let width = inputWidth + targetWidth
    static let capacity = 24_000
    /// About 95 % of the movements toward the tabs end somewhere else. One in this many of them
    /// is kept (their rows hold this number in the position column): the few that end on a tab
    /// stay in the ring about eight times longer, and a training has far fewer rows to read.
    static let missesPerKept = 8
    enum Target {
        static let ended = 0, position = 1, baselineMu = 2, baselineSigma = 3, firstOfMovement = 4
    }

    /// Take-over: the net's mean absolute error of μ on the holdout (the user's newest
    /// movements, never trained on) below the baseline's on the same rows. No minimum count
    /// (the owner's rule, Dec 11; it was 150 movements and 15 in the holdout).

    // Schedule. A training takes ~50 ms (release build, full ring), so it runs whenever
    // enough new rows have come in: at any time while Kite is open in Performance, also in
    // Low Power Mode and while the user is busy (user's rule, Dec 7).
    /// Any new movement (the owner's rule, Dec 11: learn from each at once; it was 50 rows).
    static let minNewRows = 1
    /// New rows arrive in bursts (one movement's at a time): the training waits this long
    /// after the burst that made it due.
    static let debounce: TimeInterval = 0   // no wait (was 3 s); one training at a time, the next right after

    static let netFile = "pointer.net"
    static let samplesFile = "pointer.samples"
    static let priorsFile = "pointer.priors"

    /// Train now? Once ≥ 50 rows were logged since the last training.
    static func trainingDue(newRows: Int) -> Bool { newRows >= minNewRows }

    /// What Net B learns from stored rows: how far the landing is from the baseline's μ (the
    /// position column becomes that difference), so a net that has learned nothing is the
    /// baseline and training only corrects it. Movements that ended elsewhere and were stored
    /// before `missesPerKept` are thinned here the same way. The holdout is the newest fifth of
    /// the movements that ended on a tab and all rows since (the newest 10 % of the rows held only a few).
    /// `newRows`: how many of the last `newest` stored rows are left.
    static func samples(values: [Float], rows: Int, newest: Int = 0) -> (samples: Trainer.Samples, newRows: Int) {
        var kept: [Float] = []
        kept.reserveCapacity(values.count)
        var newRows = 0, misses = 0, keeps = true
        var landings: [Int] = []
        for row in 0..<rows {
            let start = row * width, target = start + inputWidth
            let ended = values[target + Target.ended] > 0
            if values[target + Target.firstOfMovement] > 0 {
                keeps = true
                if ended {
                    landings.append(kept.count / width)
                } else if values[target + Target.position] == 0 {
                    keeps = misses % missesPerKept == 0
                    misses += 1
                }
            }
            guard keeps else { continue }
            let out = kept.count + inputWidth + Target.position
            kept.append(contentsOf: values[start..<(start + width)])
            kept[out] = ended ? values[target + Target.position] - values[target + Target.baselineMu] : 0
            if row >= rows - newest { newRows += 1 }
        }
        var samples = Trainer.Samples(values: kept, rows: kept.count / width, inputWidth: inputWidth, targetWidth: targetWidth)
        if landings.count >= 5 { samples.holdoutStart = landings[landings.count - landings.count / 5] }
        return (samples, newRows)
    }

    /// A net that is exactly the baseline: its last layer starts at 0 (σ at 0.08 strip lengths).
    static func freshNet(sizes: [Int], seed: UInt64) -> TinyNet {
        var net = TinyNet(sizes: sizes, seed: seed)
        guard sizes.last == 3 else { return net }
        let last = (sizes[sizes.count - 2] + 1) * 3
        net.withMutableParameters { p in
            for i in (p.count - last)..<p.count { p[i] = 0 }
            p[p.count - 3 + Trainer.Landing.logSigma] = -2.5
        }
        return net
    }

    /// The gate output from which the net acts: 90 % of the holdout rows that ended on a tab pass
    /// it. A fixed 0.6 never let it act: so few movements end on a tab that it is rarely that sure.
    static let gateRecall = 0.9
    static func gateThreshold(onTab gates: [Double]) -> Double {
        guard !gates.isEmpty else { return PointerMath.actGate }
        return min(PointerMath.actGate, gates.sorted()[Int(Double(gates.count) * (1 - gateRecall))])
    }

    static func gateThreshold(of net: TinyNet, on samples: Trainer.Samples) -> Double {
        let holdout = samples.holdout
        let outputs = Trainer.outputs(of: net, on: samples, rows: holdout)
        return gateThreshold(onTab: outputs.withUnsafeBufferPointer { out in
            holdout.enumerated().compactMap { i, row in
                guard samples.values[row * width + inputWidth + Target.ended] > 0 else { return nil }
                return pointEstimate(out.baseAddress! + i * net.outputCount, count: net.outputCount).gate
            }
        })
    }

    /// The take-over verdict and holdout numbers of one training.
    struct Verdict: Sendable {
        var takeover: Bool
        /// Mean |μ − landing position| on the holdout rows that ended on a tab (strip lengths).
        var netError: Float
        var baselineError: Float
        /// Mean gate output (P(ends on a tab)) on holdout rows that did / did not.
        var gateOnTab: Float
        var gateElsewhere: Float
        /// `gateThreshold`.
        var gateAt = Float(PointerMath.actGate)
        var movementsOnTab: Int
        var holdoutRows: Int
        /// The trained net replaced the previous one (never regress).
        var adopted: Bool

        static let unknownError = Float.greatestFiniteMagnitude
        var extras: [String: Float] {
            ["takeover": takeover ? 1 : 0, "netError": netError, "baselineError": baselineError,
             "gateOnTab": gateOnTab, "gateElsewhere": gateElsewhere, "gateAt": gateAt, "movementsOnTab": Float(movementsOnTab)]
        }

        init(takeover: Bool, netError: Float, baselineError: Float, gateOnTab: Float, gateElsewhere: Float,
             movementsOnTab: Int, holdoutRows: Int, adopted: Bool) {
            self.takeover = takeover
            self.netError = netError
            self.baselineError = baselineError
            self.gateOnTab = gateOnTab
            self.gateElsewhere = gateElsewhere
            self.movementsOnTab = movementsOnTab
            self.holdoutRows = holdoutRows
            self.adopted = adopted
        }

        init(extras: [String: Float]) {
            self.init(takeover: extras["takeover"] == 1, netError: extras["netError"] ?? .infinity,
                      baselineError: extras["baselineError"] ?? .infinity, gateOnTab: extras["gateOnTab"] ?? 0,
                      gateElsewhere: extras["gateElsewhere"] ?? 0, movementsOnTab: TinyNet.count(extras["movementsOnTab"]),
                      holdoutRows: 0, adopted: false)
            if let saved = extras["gateAt"], saved > 0, saved < 1 { gateAt = saved }
        }
    }

    /// One training (never on the main thread): from `current` (or a fresh seeded net),
    /// `Trainer.train` with the landing loss, keep `current` unless the new net is no worse
    /// on the holdout, then the take-over verdict on that holdout.
    static func train(values: [Float], rows: Int, current: TinyNet?, sizes: [Int] = PointerMath.sizes, seed: UInt64 = 0x5049_4E42,
                      options: Trainer.Options = Trainer.Options()) -> (net: TinyNet, verdict: Verdict)? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard rows >= 2, values.count == rows * width else { return nil }
        return train(samples(values: values, rows: rows).samples, current: current, sizes: sizes, seed: seed, options: options)
    }

    /// The same on rows already prepared by `samples`.
    static func train(_ samples: Trainer.Samples, current: TinyNet?, sizes: [Int] = PointerMath.sizes, seed: UInt64 = 0x5049_4E42,
                      options: Trainer.Options = Trainer.Options()) -> (net: TinyNet, verdict: Verdict)? {
        let current = current?.sizes == sizes ? current : nil
        let start = current ?? freshNet(sizes: sizes, seed: seed)
        var options = options
        options.oldestWeight = 0.5
        options.maxEpochs = 30   // the rows are few now (thinned)
        options.patience = 4
        let loss = Self.loss(for: sizes)
        guard let result = Trainer.train(start, on: samples, loss: loss, options: options) else { return nil }
        let adopted = Trainer.shouldAdopt(result, over: current, samples: samples, objective: .rows(loss), options: options)
        let net = adopted ? result.net : (current ?? result.net)
        var verdict = evaluate(net, on: samples, rows: result.holdout)
        verdict.adopted = adopted
        return (net, verdict)
    }

    /// The loss of an output layout: one Gaussian (`Trainer.landingLoss`) or the mixture.
    static func loss(for sizes: [Int]) -> Trainer.Loss {
        sizes.last == PointerMixture.outputCount ? PointerMixture.loss : Trainer.landingLoss
    }

    /// The point estimate and the gate of one output row (either layout).
    static func pointEstimate(_ output: UnsafePointer<Float>, count: Int) -> (mu: Double, gate: Double) {
        if count == PointerMixture.outputCount {
            return (PointerMixture.landing(output).mode, Double(TinyNet.sigmoid(output[PointerMixture.gate])))
        }
        return (Double(output[Trainer.Landing.mu]), Double(TinyNet.sigmoid(output[Trainer.Landing.gate])))
    }

    /// The take-over verdict of `net` on `rows` of `samples` (prepared: positions are distances
    /// from the baseline's μ).
    static func evaluate(_ net: TinyNet, on samples: Trainer.Samples, rows holdout: Range<Int>) -> Verdict {
        let outputs = Trainer.outputs(of: net, on: samples, rows: holdout)
        var netSum: Double = 0, baseSum: Double = 0, onTab = 0
        var gateOn: Double = 0, gateOff: Double = 0, off = 0
        var gates: [Double] = []
        for (i, row) in holdout.enumerated() {
            let target = row * width + inputWidth
            let out = i * net.outputCount
            let estimate = outputs.withUnsafeBufferPointer { pointEstimate($0.baseAddress! + out, count: net.outputCount) }
            let gate = estimate.gate
            if samples.values[target + Target.ended] > 0 {
                let position = Double(samples.values[target + Target.position])
                netSum += abs(estimate.mu - position)
                baseSum += abs(position)
                gateOn += gate
                gates.append(gate)
                onTab += 1
            } else {
                gateOff += gate
                off += 1
            }
        }
        var movements = 0
        for row in 0..<samples.rows {
            let target = row * width + inputWidth
            if samples.values[target + Target.ended] > 0, samples.values[target + Target.firstOfMovement] > 0 { movements += 1 }
        }
        // No holdout row ended on a tab: "unknown", as a finite number (the weight file takes no other).
        let netError = onTab > 0 ? Float(netSum / Double(onTab)) : Verdict.unknownError
        let baselineError = onTab > 0 ? Float(baseSum / Double(onTab)) : Verdict.unknownError
        var verdict = Verdict(takeover: onTab > 0 && netError < baselineError,
                       netError: netError, baselineError: baselineError,
                       gateOnTab: onTab > 0 ? Float(gateOn / Double(onTab)) : 0,
                       gateElsewhere: off > 0 ? Float(gateOff / Double(off)) : 0,
                       movementsOnTab: movements, holdoutRows: holdout.count, adopted: false)
        verdict.gateAt = Float(gateThreshold(onTab: gates))
        return verdict
    }

    /// The sample ring and the queue its appends run on (file I/O never on the main thread).
    final class Store: @unchecked Sendable {
        let queue = DispatchQueue(label: "kite.pointer.samples", qos: .utility)
        /// Writes `pointer.net` (only on `queue`).
        let net = NetWriter()
        private var stores: [URL: SampleStore] = [:]
        private var era = 0
        private let lock = NSLock()

        /// Bumped by `Predict.forget()`: rows labelled before it are not appended after it.
        var generation: Int {
            lock.lock()
            defer { lock.unlock() }
            return era
        }

        func forget() {
            lock.lock()
            era += 1
            lock.unlock()
        }

        /// The store of `directory` (one instance per file, SampleStore's rule).
        func store(in directory: URL) -> SampleStore {
            lock.lock()
            defer { lock.unlock() }
            let url = directory.appendingPathComponent(PointerLearning.samplesFile)
            if let store = stores[url] { return store }
            let store = SampleStore(url: url, width: PointerLearning.width, capacity: PointerLearning.capacity)
            stores[url] = store
            return store
        }
    }
}

/// Net B's two-component output (`PointerMath.mixtureSizes`), for movements that could go
/// to either of two places (the pointer heading between two tabs, or one that will stop
/// short): [μ₁, log σ₁, μ₂, log σ₂, mix logit, gate logit], target [ended 0/1, position 0…1].
/// loss = BCE(gate, ended) + ended · −log(π·N(position | μ₁, σ₁) + (1 − π)·N(position | μ₂, σ₂)),
/// π = sigmoid(mix logit). With responsibilities rₖ = πₖNₖ / Σ: dμₖ = −rₖ(y − μₖ)/σₖ²,
/// d log σₖ = rₖ(1 − zₖ²), d mix = π − r₁. log σ clamped to `Trainer.Landing.logSigmaRange`
/// like the single Gaussian's (only a gradient back into the range passes).
enum PointerMixture {
    static let mu1 = 0, logSigma1 = 1, mu2 = 2, logSigma2 = 3, mix = 4, gate = 5
    static let outputCount = 6

    static func landing(_ out: UnsafePointer<Float>) -> PointerMath.Landing {
        let range = Trainer.Landing.logSigmaRange
        let s1 = Foundation.exp(min(max(out[logSigma1], range.lowerBound), range.upperBound))
        let s2 = Foundation.exp(min(max(out[logSigma2], range.lowerBound), range.upperBound))
        return PointerMath.Landing(mu1: Double(out[mu1]), sigma1: Double(s1), mu2: Double(out[mu2]), sigma2: Double(s2),
                                   w1: Double(TinyNet.sigmoid(out[mix])))
    }

    static let loss: Trainer.Loss = { output, target, gradient in
        let ended = target[Trainer.Landing.ended]
        let zGate = output[gate]
        // BCE on the gate logit: softplus(z) − y·z.
        let gateLoss = max(zGate, 0) - zGate * ended + Foundation.log1p(Foundation.exp(-abs(zGate)))
        gradient[gate] = TinyNet.sigmoid(zGate) - ended
        guard ended > 0 else {
            for i in [mu1, logSigma1, mu2, logSigma2, mix] { gradient[i] = 0 }
            return gateLoss
        }
        let range = Trainer.Landing.logSigmaRange
        let y = target[Trainer.Landing.position]
        let raw1 = output[logSigma1], raw2 = output[logSigma2]
        let l1 = min(max(raw1, range.lowerBound), range.upperBound), l2 = min(max(raw2, range.lowerBound), range.upperBound)
        let s1 = Foundation.exp(l1), s2 = Foundation.exp(l2)
        let z1 = (y - output[mu1]) / s1, z2 = (y - output[mu2]) / s2
        let pi = TinyNet.sigmoid(output[mix])
        // log(πₖ Nₖ), without ½ log 2π (added at the end), in a stable log-sum-exp.
        let a1 = Foundation.log(max(pi, 1e-12)) - l1 - 0.5 * z1 * z1
        let a2 = Foundation.log(max(1 - pi, 1e-12)) - l2 - 0.5 * z2 * z2
        let top = max(a1, a2)
        let e1 = Foundation.exp(a1 - top), e2 = Foundation.exp(a2 - top)
        let sum = e1 + e2
        let r1 = e1 / sum, r2 = e2 / sum
        let nll = -(top + Foundation.log(sum)) + 0.918_938_5
        gradient[mu1] = -r1 * z1 / s1
        gradient[mu2] = -r2 * z2 / s2
        var d1 = r1 * (1 - z1 * z1), d2 = r2 * (1 - z2 * z2)
        if (raw1 < range.lowerBound && d1 > 0) || (raw1 > range.upperBound && d1 < 0) { d1 = 0 }
        if (raw2 < range.lowerBound && d2 > 0) || (raw2 > range.upperBound && d2 < 0) { d2 = 0 }
        gradient[logSigma1] = d1
        gradient[logSigma2] = d2
        gradient[mix] = pi - r1
        return gateLoss + nll
    }
}

/// Selection times per tab, for the tab prior (1 + Σ exp(−age / 7 days), normalised over the
/// strip). Bounded: 16 times per tab, 1,024 tabs (the least recently selected go first),
/// nothing older than 60 days (its weight would be under 0.0002).
/// Tabs are keyed by a salted hash of their id (rule 10), never the id itself: the file can't
/// be matched to the session's tabs without its salt, which goes with it at `Predict.forget()`.
struct PointerPriors {
    static let perTab = 16, maxTabs = 1024
    static let maxAge: TimeInterval = 60 * 24 * 3600
    /// By hashed tab id (`key`).
    private(set) var selections: [UUID: [Double]] = [:]
    private(set) var salt = UUID() { didSet { keys.removeAll() } }
    /// `key` of the tabs asked about, in memory only: `weight` asks for every tab at every
    /// mouse move toward the tabs.
    private var keys: [UUID: UUID] = [:]
    /// The last selections by tab id, in memory only: replayed when the file's salt replaces
    /// this run's (`merge`), since hashed keys can't be re-keyed.
    private var recent: [(id: UUID, time: Double)] = []

    /// SHA-256 of salt + tab id, its first 16 bytes.
    func key(_ id: UUID) -> UUID {
        var hasher = SHA256()
        withUnsafeBytes(of: salt.uuid) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: id.uuid) { hasher.update(bufferPointer: $0) }
        return hasher.finalize().withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    /// The selection times kept for tab `id`.
    func times(for id: UUID) -> [Double]? { selections[key(id)] }

    mutating func record(_ id: UUID, at time: Double) {
        recent.append((id, time))
        if recent.count > 64 { recent.removeFirst(recent.count - 64) }
        insert(key(id), time)
    }

    private mutating func insert(_ id: UUID, _ time: Double) {
        var times = selections[id] ?? []
        times.append(time)
        if times.count > Self.perTab { times.removeFirst(times.count - Self.perTab) }
        selections[id] = times
        if selections.count > Self.maxTabs {
            let stalest = selections.min { ($0.value.last ?? 0) < ($1.value.last ?? 0) }
            if let stalest { selections[stalest.key] = nil }
        }
    }

    /// Adds what the file holds to the selections made while it was being read.
    /// The file's salt wins: what was recorded under this run's own while the file was read is
    /// recorded again under it.
    mutating func merge(earlier: PointerPriors) {
        if earlier.salt != salt {
            salt = earlier.salt
            selections.removeAll()
            for entry in recent { insert(key(entry.id), entry.time) }
        }
        for (id, times) in earlier.selections { selections[id] = Array((times + (selections[id] ?? [])).suffix(Self.perTab)) }
        while selections.count > Self.maxTabs {   // the file was full and tabs were selected while it was read
            guard let stalest = selections.min(by: { ($0.value.last ?? 0) < ($1.value.last ?? 0) }) else { break }
            selections[stalest.key] = nil
        }
    }

    mutating func weight(_ id: UUID, now: Double) -> Double {
        let key = keys[id] ?? key(id)
        if keys[id] == nil {
            if keys.count >= Self.maxTabs { keys.removeAll() }
            keys[id] = key
        }
        return PointerMath.priorWeight(selections: selections[key] ?? [], now: now)
    }

    /// Everything, the salt included.
    mutating func removeAll() {
        selections.removeAll()
        recent.removeAll()
        salt = UUID()
    }

    /// "KTPP", UInt32 version 2, 16-byte salt, UInt32 tab count, per tab: 16-byte hashed id, UInt8 n, n × Float64
    /// (seconds since 2001); UInt32 FNV-1a of everything before it. Little-endian.
    static let magic: UInt32 = 0x5050_544B
    func encoded(now: Double) -> Data {
        var data = Data()
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let kept = selections.compactMapValues { times -> [Double]? in
            let recent = times.filter { now - $0 < Self.maxAge }
            return recent.isEmpty ? nil : recent
        }
        put(Self.magic)
        put(UInt32(2))
        withUnsafeBytes(of: salt.uuid) { data.append(contentsOf: $0) }
        put(UInt32(kept.count))
        for (id, times) in kept {
            withUnsafeBytes(of: id.uuid) { data.append(contentsOf: $0) }
            put(UInt8(times.count))
            for time in times { put(time.bitPattern) }
        }
        put(data.withUnsafeBytes { TinyNet.checksum($0) })
        return data
    }

    /// Nil for anything that isn't a whole, intact file of this format.
    static func decode(_ data: Data) -> PointerPriors? {
        guard data.count >= 32, data.count <= 1 << 20 else { return nil }
        return data.withUnsafeBytes { raw -> PointerPriors? in
            let body = UnsafeRawBufferPointer(rebasing: raw[0..<(raw.count - 4)])
            guard raw.loadUnaligned(fromByteOffset: raw.count - 4, as: UInt32.self).littleEndian == TinyNet.checksum(body) else { return nil }
            var position = 0
            func read<T: FixedWidthInteger>(_: T.Type) -> T? {
                guard position + MemoryLayout<T>.size <= body.count else { return nil }
                defer { position += MemoryLayout<T>.size }
                return T(littleEndian: body.loadUnaligned(fromByteOffset: position, as: T.self))
            }
            guard read(UInt32.self) == magic, read(UInt32.self) == 2, position + 16 <= body.count else { return nil }
            let salt = body.loadUnaligned(fromByteOffset: position, as: uuid_t.self)
            position += 16
            guard let count = read(UInt32.self), count <= maxTabs else { return nil }
            var priors = PointerPriors()
            priors.salt = UUID(uuid: salt)
            for _ in 0..<count {
                guard position + 16 <= body.count else { return nil }
                let id = body.loadUnaligned(fromByteOffset: position, as: uuid_t.self)
                position += 16
                guard let n = read(UInt8.self), Int(n) <= perTab else { return nil }
                var times: [Double] = []
                for _ in 0..<n {
                    guard let bits = read(UInt64.self), Double(bitPattern: bits).isFinite else { return nil }
                    times.append(Double(bitPattern: bits))
                }
                priors.selections[UUID(uuid: id)] = times
            }
            return position == body.count ? priors : nil
        }
    }
}

// MARK: The predictor's learning

extension PointerPredictor {
    var netURL: URL { Predict.directory.appendingPathComponent(PointerLearning.netFile) }
    var priorsURL: URL { Predict.directory.appendingPathComponent(PointerLearning.priorsFile) }
    var sampleStore: SampleStore { learning.store(in: Predict.directory) }

    /// Performance starts: the net and the priors are read from disk (off the main thread, after
    /// any write still queued). Then one training when ≥ 50 rows are new since the last (it
    /// starts from the stored net, so only after it is loaded). `trainNow`: the mode was just
    /// switched (it trains even when self-tests turned `autoTrains` off).
    func loadLearned(trainNow: Bool) {
        let netURL = netURL, priorsURL = priorsURL, generation = generation
        learning.queue.async {
            let saved = TinyNet.load(contentsOf: netURL, schemaVersion: PointerMath.schemaVersion, sizes: PointerMath.sizes)
                ?? TinyNet.load(contentsOf: netURL, schemaVersion: PointerMath.schemaVersion, sizes: PointerMath.mixtureSizes)
            let priors = (try? Data(contentsOf: priorsURL)).flatMap(PointerPriors.decode)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let predictor = PointerPredictor.instance, predictor.isActive, predictor.generation == generation else { return }
                    if let saved { predictor.install(saved) }
                    if let priors { predictor.priors.merge(earlier: priors) }
                    predictor.priorsLoaded = true
                    // Rows logged before the last quit or switch that no training has seen yet count too.
                    if trainNow || predictor.autoTrains { predictor.trainIfUseful(reason: .modeSwitch) }
                }
            }
        }
    }

    /// Install a net read from its file (or just trained): the verdict in its extras decides
    /// whether it or the baseline predicts.
    func install(_ saved: TinyNet.Saved) {
        net = saved.net
        verdict = PointerLearning.Verdict(extras: saved.extras)
        netTakesOver = saved.extras["takeover"] == 1
        trainedSampleCount = saved.samples
        feedbackExtras = saved.extras
        lastTrained = saved.extras["trainedAt"].map { Date(timeIntervalSinceReferenceDate: Double($0) * 3600) }
    }

    /// Performance ends: what was learned stays on disk; nothing stays in memory.
    func unloadLearned() {
        savePriors()
        learning.queue.async { [learning] in learning.net.flush() }
        generation += 1
        net = nil
        netTakesOver = false
        verdict = nil
        lastTrained = nil
        trainedSampleCount = 0
        feedbackExtras = [:]
        trainingWanted?.cancel()
        trainingWanted = nil
        priorsLoaded = false
        priors.removeAll()
        for entry in selectionTokens.values { entry.model.model?.removeObserver(entry.token) }
        selectionTokens.removeAll()
    }

    /// `Predict.forget()`: drop the net, the samples, the priors and the in-flight state (the
    /// files themselves are deleted by `forget`).
    func forget() {
        generation += 1
        learning.forget()
        // A write already running on the queue finishes before `Predict.forget` deletes the
        // files; any queued after it sees the new generation and writes nothing.
        learning.queue.sync {}
        net = nil
        netTakesOver = false
        verdict = nil
        lastTrained = nil
        trainedSampleCount = 0
        feedbackExtras = [:]
        priorsLoaded = false
        priors.removeAll()
        pendingRows.removeAll()
        pendingSince = nil
        priorsSave?.cancel()
        priorsSave = nil
        lastLoggedTotal = 0
        trainingWanted?.cancel()
        trainingWanted = nil
    }

    // MARK: Priors

    /// Selections in the tracked window's model feed the tab prior (Performance only).
    func observeSelections(in model: BrowserModel) {
        let key = ObjectIdentifier(model)
        guard selectionTokens[key]?.model.model == nil else { return }
        selectionTokens = selectionTokens.filter { $0.value.model.model != nil }   // closed windows
        let token = model.observe { [weak model] event in
            guard case .selection = event, let model, let tab = model.selectedTab else { return }
            MainActor.assumeIsolated { PointerPredictor.instance?.noteSelection(tab, in: model) }
        }
        selectionTokens[key] = (WeakModel(model), token)
    }

    func noteSelection(_ tab: Tab, in model: BrowserModel) {
        guard isActive, !model.isPrivate, !tab.isPrivate, tab.agentClient == nil, !model.isAgentTab(tab) else { return }
        priors.record(tab.id, at: wallClock().timeIntervalSinceReferenceDate)
        schedulePriorsSave()
    }

    /// Selections are written at most every 10 s, off the main thread.
    private func schedulePriorsSave() {
        guard priorsSave == nil else { return }
        let work = DispatchWorkItem { MainActor.assumeIsolated { PointerPredictor.instance?.savePriors() } }
        priorsSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    func savePriors() {
        priorsSave?.cancel()
        priorsSave = nil
        guard !priors.selections.isEmpty else { return }
        let now = wallClock().timeIntervalSinceReferenceDate, url = priorsURL
        let learning = learning, era = learning.generation
        if priorsLoaded {
            let data = priors.encoded(now: now)
            learning.queue.async {
                guard learning.generation == era else { return }   // forgotten since
                try? data.write(to: url, options: .atomic)
            }
        } else {
            // The initial async load hasn't merged on-disk priors yet: merge on the I/O
            // queue so a quick quit or mode switch never overwrites earlier launches' priors.
            let snapshot = priors
            learning.queue.async {
                guard learning.generation == era else { return }
                var merged = snapshot
                if let earlier = (try? Data(contentsOf: url)).flatMap(PointerPriors.decode) {
                    merged.merge(earlier: earlier)
                }
                try? merged.encoded(now: now).write(to: url, options: .atomic)
            }
        }
    }

    /// Quit / update handoff: flushes debounced tab priors and drains every queued sample and net write.
    static func flushForQuit() {
        guard let instance else { return }
        instance.savePriors()
        instance.learning.queue.sync { instance.learning.net.flush() }
    }

    // MARK: Samples and training

    /// Labelled rows of one movement: appended on the store's queue, then the schedule is checked.
    func appendSamples(_ rows: [Float]) {
        let store = sampleStore, generation = generation, learning = learning, era = learning.generation
        learning.queue.async {
            guard learning.generation == era else { return }
            store.append(rows: rows)
            let total = store.totalAppended
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let predictor = PointerPredictor.instance, predictor.generation == generation else { return }
                    predictor.samplesLogged(total: total)
                }
            }
        }
    }

    /// Rows logged since the last training (all of them after `forget` restarted the ring).
    func newRows(total: Int) -> Int { total >= trainedSampleCount ? total - trainedSampleCount : total }

    private func samplesLogged(total: Int) {
        lastLoggedTotal = total
        if autoTrains { trainIfUseful(reason: .schedule) }
    }

    enum TrainingReason { case schedule, modeSwitch }

    /// Schedule: ≥ 50 rows logged since the last training → train 3 s after the last of them
    /// arrived (a burst of movements is one training). Mode switch to Performance: train once
    /// now when ≥ 50 rows were logged since the last training. Never more than one at a time;
    /// one that comes due while another runs starts when it ends (`train`).
    func trainIfUseful(reason: TrainingReason) {
        guard isActive, !trainingRunning else { return }
        guard Predict.mayTrain else {
            Predict.afterLowPower("pointer") { PointerPredictor.instance?.trainIfUseful(reason: .schedule) }
            return
        }
        switch reason {
        case .modeSwitch:
            let store = sampleStore
            learning.queue.async {
                let total = store.totalAppended
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let predictor = PointerPredictor.instance, predictor.isActive,
                              PointerLearning.trainingDue(newRows: predictor.newRows(total: total)) else { return }
                        predictor.lastLoggedTotal = max(predictor.lastLoggedTotal, total)
                        predictor.train(completion: nil)
                    }
                }
            }
        case .schedule:
            guard PointerLearning.trainingDue(newRows: newRows(total: lastLoggedTotal)) else { return }
            trainingWanted?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.setEventHandler { MainActor.assumeIsolated { PointerPredictor.instance?.debounceEnded() } }
            timer.schedule(deadline: .now() + trainingDebounce)
            timer.resume()
            trainingWanted = timer
        }
    }

    private func debounceEnded() {
        trainingWanted?.cancel()
        trainingWanted = nil
        guard isActive, !trainingRunning, PointerLearning.trainingDue(newRows: newRows(total: lastLoggedTotal)) else { return }
        guard Predict.mayTrain else {
            Predict.afterLowPower("pointer") { PointerPredictor.instance?.trainIfUseful(reason: .schedule) }
            return
        }
        train(completion: nil)
    }

    /// Trains on a utility queue; writes the weight file (atomically: schema version, rows
    /// logged so far, the verdict and the time in its extras), then installs the result.
    func train(completion: (@MainActor (PointerLearning.Verdict?) -> Void)?) {
        guard !trainingRunning else { completion?(nil); return }
        trainingRunning = true
        let store = sampleStore, url = netURL, current = net, learning = learning, era = learning.generation
        let previous = trainedSampleCount, prior = feedbackExtras
        let trainedAt = Float(wallClock().timeIntervalSinceReferenceDate / 3600)
        DispatchQueue.global(qos: .utility).async {
            guard learning.generation == era else {   // forgotten before it started: the files stay untouched
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        PointerPredictor.instance?.trainingRunning = false
                        completion?(nil)
                    }
                }
                return
            }
            let (data, total) = learning.queue.sync { Trainer.Feedback.read(store, previous: previous, current: current, extras: prior) }
            let (samples, newRows) = PointerLearning.samples(values: data.values, rows: data.rows, newest: total - previous)
            var feedback = Trainer.Feedback(samples, newRows: newRows, current: current, extras: prior,
                                            objective: .rows(Trainer.landingLoss))
            let schema = PointerMath.schemaVersion
            let outcome: (net: TinyNet, verdict: PointerLearning.Verdict)?
            if feedback.consolidate {
                let base = feedback.checkpoint(url, schema: schema, sizes: PointerMath.sizes)
                outcome = PointerLearning.train(samples, current: base)
            } else {
                outcome = current.map { ($0, PointerLearning.Verdict(extras: prior)) }
            }
            var saved: TinyNet.Saved?
            if let outcome {
                var extras = outcome.verdict.extras
                var live = feedback.update(outcome.net, extras: &extras)
                // Keep the deployed weights if a full rebuild loses ground on recent movements.
                if feedback.consolidate, let current {
                    func loss(_ net: TinyNet) -> Float {
                        Trainer.meanLoss(of: net, on: samples, rows: samples.holdout, loss: Trainer.landingLoss)
                    }
                    if !Trainer.isNoWorse(candidateLoss: loss(live), currentLoss: loss(current)) {
                        live = current
                        extras["onlineKept", default: 0] += 1
                        extras["takeover"] = prior["takeover"] ?? 0
                    }
                }
                if feedback.consolidate { extras["gateAt"] = Float(PointerLearning.gateThreshold(of: live, on: samples)) }
                extras["trainedAt"] = trainedAt
                learning.queue.sync {
                    let written = learning.net.write(now: feedback.consolidate) { [live, extras] in
                        learning.generation == era
                            && (try? live.write(to: url, schemaVersion: schema, sampleCount: UInt64(total), extras: extras)) != nil
                    }
                    guard learning.generation == era, written else { return }
                    feedback.saveCheckpoint(outcome.net, to: url, schema: schema)
                    saved = TinyNet.Saved(net: live, sampleCount: UInt64(total), extras: extras)
                }
            }
            let verdict = outcome?.verdict
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let predictor = PointerPredictor.instance else { return }
                    predictor.trainingRunning = false
                    if learning.generation != era {   // forgotten while training: nothing was written
                        completion?(nil)
                        return
                    }
                    if let saved, predictor.isActive {
                        predictor.install(saved)
                    } else if outcome != nil, predictor.isActive {
                        // Trained but not written (disk full…): still one training for these rows.
                        predictor.lastTrained = Date(timeIntervalSinceReferenceDate: Double(trainedAt) * 3600)
                        predictor.trainedSampleCount = total
                    }
                    completion?(verdict)
                    // Rows that came in while it ran may already make the next one due.
                    if predictor.autoTrains, predictor.lastLoggedTotal > total { predictor.trainIfUseful(reason: .schedule) }
                }
            }
        }
    }
}
