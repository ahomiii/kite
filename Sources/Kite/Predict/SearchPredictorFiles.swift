import Foundation

/// The search predictor's files in `Predict.directory`, all touched on one serial utility
/// queue, never on the main thread:
/// - `salt`: 8 random bytes keying every hash (shared with any part that hashes; created
///   once, never overwritten);
/// - `search.stats`: `SearchPredictorStats`;
/// - `search-v2.samples`: the `SampleStore` ring of Net A's sample rows (`SearchNet.width`
///   wide, `SearchNet.capacity` rows). Schema 1's `search.samples` is migrated into it the
///   first time it is opened (`SearchNet.migrate`), then deleted;
/// - `search.net`: Net A's weights, θ and Platt scaling (`TinyNet` file, schema version 2; a
///   schema 1 file there is ignored and replaced at the next training).
///
/// `Predict.forget()` calls `invalidate()` (through the predictor's forgetter) before it
/// deletes the files: every write checks the generation it was asked in under the same lock,
/// so nothing queued before the forget can bring old data back.
final class SearchPredictorFiles: @unchecked Sendable {
    let saltURL: URL
    let statsURL: URL
    let samplesURL: URL
    let v1SamplesURL: URL
    let netURL: URL
    let queue = DispatchQueue(label: "kite.predict.search", qos: .utility)

    /// `lock` guards `generation` only (the main thread reads it); `ioLock` is held for a
    /// whole read or write, so `invalidate` can wait for one in flight.
    private let lock = NSLock()
    private let ioLock = NSLock()
    private var generation = 0
    /// Only on `queue`.
    private var store: SampleStore?

    init(directory: URL) {
        saltURL = directory.appendingPathComponent("salt")
        statsURL = directory.appendingPathComponent("search.stats")
        samplesURL = directory.appendingPathComponent("search-v2.samples")
        v1SamplesURL = directory.appendingPathComponent("search.samples")
        netURL = directory.appendingPathComponent("search.net")
    }

    func invalidate() {
        lock.withLock { generation += 1 }
        ioLock.withLock {}   // a write in flight is done before the caller deletes the files
        queue.async { self.store = nil }
    }

    private var currentGeneration: Int { lock.withLock { generation } }

    /// What a caller captures before work that ends in a write (`train(…, asked:)`): a forget
    /// in between makes the write a no-op.
    var generationToken: Int { currentGeneration }

    /// Runs `body` (file I/O, off the main thread) if no `invalidate()` happened since `asked`;
    /// an `invalidate()` during it waits for its end.
    private func ifCurrent(_ asked: Int, _ body: () -> Void) {
        ioLock.withLock { if currentGeneration == asked { body() } }
    }

    private func sampleStore() -> SampleStore {
        if let store { return store }
        let made = SampleStore(url: samplesURL, width: SearchNet.width, capacity: SearchNet.capacity)
        migrateV1(into: made)
        store = made
        return made
    }

    /// Schema 1's samples, if any, become the first rows of the new store (only while it is
    /// empty: a crash after the copy and before the delete doesn't copy them twice).
    private func migrateV1(into store: SampleStore) {
        guard FileManager.default.fileExists(atPath: v1SamplesURL.path) else { return }
        if store.totalAppended == 0 {
            let old = SampleStore(url: v1SamplesURL, width: SearchNet.V1.width, capacity: SearchNet.V1.capacity)
            let (rows, values) = old.readAll()
            if rows > 0 { store.append(rows: SearchNet.migrate(v1: values, rows: rows)) }
        }
        try? FileManager.default.removeItem(at: v1SamplesURL)
    }

    /// The salt, created if there is none (without overwriting one another part just made).
    private func salt() -> UInt64 {
        func read() -> UInt64? {
            guard let data = try? Data(contentsOf: saltURL), data.count == 8 else { return nil }
            return UInt64(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
        }
        if let existing = read() { return existing }
        let value = UInt64.random(in: .min ... .max)
        let data = withUnsafeBytes(of: value.littleEndian) { Data($0) }
        try? FileManager.default.createDirectory(at: saltURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? data.write(to: saltURL, options: .withoutOverwriting)) == nil, let existing = read() { return existing }
        return value
    }

    // MARK: Statistics

    /// The statistics (empty ones under a new salt the first time); nil after an `invalidate()`.
    func loadStats(_ completion: @escaping @Sendable (SearchPredictorStats?) -> Void) {
        let asked = currentGeneration
        queue.async {
            var result: SearchPredictorStats?
            self.ifCurrent(asked) {
                let salt = self.salt()
                let data = try? Data(contentsOf: self.statsURL)
                result = data.flatMap { SearchPredictorStats.decode($0, salt: salt) } ?? SearchPredictorStats(salt: salt)
            }
            completion(result)
        }
    }

    func writeStats(_ stats: SearchPredictorStats) {
        let asked = currentGeneration
        queue.async {
            self.ifCurrent(asked) { try? stats.encoded().write(to: self.statsURL, options: .atomic) }
        }
    }

    /// Synchronously merges `pendingPicks` into whatever is on disk and writes `search.stats`
    /// atomically (used on quit if picks arrived before the initial async load finished).
    func mergeAndWritePendingPicksSync(_ picks: [(key: String, prefixes: [String], time: SearchTime)]) {
        guard !picks.isEmpty else { return }
        let asked = currentGeneration
        queue.sync {
            self.ifCurrent(asked) {
                let salt = self.salt()
                let data = try? Data(contentsOf: self.statsURL)
                var stats = data.flatMap { SearchPredictorStats.decode($0, salt: salt) } ?? SearchPredictorStats(salt: salt)
                for pick in picks { stats.recordPick(pick.key, prefixes: pick.prefixes, time: pick.time) }
                try? stats.encoded().write(to: self.statsURL, options: .atomic)
            }
        }
    }

    /// Waits for every queued write (samples, stats, trained net) to finish on disk.
    func flushSync() {
        queue.sync {}
    }

    // MARK: Samples

    /// Appends one commit's rows: `snapshots` gives the row count of each snapshot, in order.
    /// The group and commit columns are filled here from the store's row count. Completion:
    /// rows ever appended (nil after an `invalidate()`).
    func append(_ rows: [Float], snapshots: [Int], completion: @escaping @Sendable (Int?) -> Void) {
        let asked = currentGeneration
        queue.async {
            var total: Int?
            self.ifCurrent(asked) {
                let store = self.sampleStore()
                var rows = rows
                let base = store.totalAppended
                let modulus = 1 << 24
                let commit = Float(base % modulus)
                var offset = 0
                for count in snapshots {
                    let group = Float((base + offset) % modulus)
                    for row in offset..<(offset + count) {
                        rows[row * SearchNet.width + SearchNet.Column.group] = group
                        rows[row * SearchNet.width + SearchNet.Column.commit] = commit
                    }
                    offset += count
                }
                store.append(rows: rows)
                total = store.totalAppended
            }
            completion(total)
        }
    }

    // MARK: Net

    /// The saved net (nil: none, or another schema or shape) and the rows ever appended.
    func loadNet(_ completion: @escaping @Sendable (TinyNet.Saved?, Int?) -> Void) {
        let asked = currentGeneration
        queue.async {
            var saved: TinyNet.Saved?
            var total: Int?
            self.ifCurrent(asked) {
                saved = TinyNet.load(contentsOf: self.netURL, schemaVersion: SearchNet.schemaVersion, sizes: SearchNet.sizes)
                total = self.sampleStore().totalAppended
            }
            completion(saved, total)
        }
    }

    /// Trains on every stored row, with the pretraining's synthetic sessions from `sites` mixed
    /// in at a low weight while there are fewer than `SearchPretrain.realCommitsToTakeOver`
    /// real commits (see `SearchNet.train`), and writes the kept net with its extras and
    /// `trainedAt` (days since the reference date) atomically. `asked`: `generationToken` when
    /// the caller decided to train. Completion: the outcome (nil: too few rows, or
    /// invalidated), the rows the training saw and its duration in seconds.
    func train(current: TinyNet?, previous: Int, prior: [String: Float], sites: [SearchPretrain.Site], prequential: SearchPredictorStats.Prequential, now: Date,
               asked: Int, completion: @escaping @Sendable (SearchNet.Outcome?, Int?, TimeInterval) -> Void) {
        queue.async {
            guard self.currentGeneration == asked else { completion(nil, nil, 0); return }
            let started = DispatchTime.now().uptimeNanoseconds
            func seconds() -> TimeInterval { Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9 }
            let store = self.sampleStore()
            let ((rows, values), total) = Trainer.Feedback.read(store, previous: previous, current: current, extras: prior)
            let samples = Trainer.Samples(values: values, rows: rows, inputWidth: SearchFeatures.count, targetWidth: SearchNet.targetWidth)
            var feedback = Trainer.Feedback(samples, newRows: total - previous, current: current, extras: prior,
                                            objective: SearchNet.objective, weight: SearchNet.Target.weight)
            let schema = SearchNet.schemaVersion
            let commits: Int
            if feedback.consolidate { commits = SearchNet.commits(in: samples) }
            else {
                let fresh = Trainer.Samples(values: Array(values.suffix(feedback.fresh.count * SearchNet.width)),
                    rows: feedback.fresh.count, inputWidth: SearchFeatures.count, targetWidth: SearchNet.targetWidth)
                commits = TinyNet.count(prior["commits"]) + SearchNet.commits(in: fresh)
            }
            var outcome: SearchNet.Outcome
            if !feedback.consolidate, let current {
                let evaluation = SearchNet.Evaluation(netTop1: prior["netTop1"] ?? 0, ruleTop1: prior["ruleTop1"] ?? 0,
                    precision: prior["precision"] ?? 0, calibrationError: prior["ece"] ?? 0)
                outcome = SearchNet.Outcome(net: current, adopted: true, evaluation: evaluation, commits: commits,
                    a: prior["a"] ?? 1, b: prior["b"] ?? 0, theta: prior["theta"] ?? SearchNet.defaultTheta,
                    syntheticRows: TinyNet.count(prior["synthetic"]))
            } else {
                let weight = SearchPretrain.weight(realCommits: commits)
                let synthetic = weight > 0 ? SearchPretrain.samples(sites: sites, now: now, weight: weight) : nil
                let base = feedback.checkpoint(self.netURL, schema: schema, sizes: SearchNet.sizes)
                guard let fit = SearchNet.train(samples, synthetic: synthetic, current: base, prequential: prequential) else {
                    completion(nil, total, seconds()); return
                }
                outcome = fit
            }
            let base = outcome.net
            // Synthetic history may fill the training split. Teach all real lists left out.
            if feedback.consolidate, outcome.syntheticRows > 0 {
                let all = rows + outcome.syntheticRows
                let priorRows = max(0, rows - max(1, all / 10))
                feedback.includeFrom(priorRows)
            }
            outcome.net = feedback.update(base, extras: &outcome.feedback)
            var written = false
            self.ifCurrent(asked) {
                var extras = outcome.extras
                extras["trainedAt"] = Float(now.timeIntervalSinceReferenceDate / 86_400)
                guard (try? outcome.net.write(to: self.netURL, schemaVersion: schema, sampleCount: UInt64(total), extras: extras)) != nil else { return }
                feedback.saveCheckpoint(base, to: self.netURL, schema: schema)
                written = true
            }
            completion(written ? outcome : nil, written ? total : nil, seconds())
        }
    }

    #if DEBUG
    /// Self-tests: every stored sample row, after what is queued.
    func samplesForTesting() -> Trainer.Samples {
        queue.sync {
            let (rows, values) = sampleStore().readAll()
            return Trainer.Samples(values: values, rows: rows, inputWidth: SearchFeatures.count, targetWidth: SearchNet.targetWidth)
        }
    }

    /// Self-tests: waits for everything queued.
    func drainForTesting() { queue.sync {} }
    #endif
}
