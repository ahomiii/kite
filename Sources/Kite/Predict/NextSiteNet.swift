import AppKit

/// Net D, "next site" (docs/predict-nets/netd.md): which of the user's sites the next
/// navigation they start themselves (new tab page, typed, bookmark) goes to, from the time of
/// day, the day of the week, how it starts and the last two sites. The model is
/// `NextSiteModel`; this is its service on the main actor: files, training, the two answers.
///
/// - `prior(forHost:)`: P(next navigation → this host) now, typed in the bar. Sync, cached
///   per context (10-minute slot, last two hosts); nil until the net has earned it.
/// - `newTabGuess(_:)`: the page to load for a new tab page shown now and its probability;
///   nil when below the calibrated θ. The host's key is turned back into the user's most
///   visited URL on that host from history (never stored in clear).
///
/// Acts only in Performance with `Predict.modelsAllowed`, and only once it has earned it against
/// both baselines prequentially (`NextSiteModel.Score.netEarned`). Its new tab guess is then used
/// only when it is as sure as it was where it did at least as well as the rule
/// (`NextSiteModel.Score.netLeads`); `prior` is a probability, not a pick, and needs the gate only. Trains on the journal's queue
/// (utility QoS) as soon as 20 new target navigations have arrived (debounced 5 s), one
/// training at a time, never regressing (Trainer.shouldAdopt).
@MainActor
final class NextSiteNet {
    static let shared = NextSiteNet()

    struct Timings {
        /// Every new target navigation, no wait (the owner's rule, Dec 11; it was 20, after 5 s).
        var minNewRows = 1
        var debounce: TimeInterval = 0
    }
    var timings = Timings()
    var now: @MainActor () -> Date = { Date() }

    private(set) var predictor: NextSiteModel.Predictor?
    private(set) var extras: [String: Float] = [:]
    private var workspace: TinyNet.Workspace?
    private var loaded = false
    private var loading = false
    private var training = false
    private var newRows = 0
    /// Target navigations in the journal (known after the load): no training below
    /// `NextSiteModel.minRows`.
    private var totalRows = 0
    private var pendingTraining: DispatchWorkItem?
    /// Bumped by a forget or Efficiency: answers to older loads and trainings are ignored.
    private var token = 0
    private var attached = false

    /// Context cache: one probability vector per (10-minute slot, context, last two hosts).
    private struct CacheKey: Hashable { let slot: Int; let context: Int; let last: UInt64; let last2: UInt64 }
    private var cacheKey: CacheKey?
    private var cached: [Float] = []

    private let netURL: URL
    private let vocabURL: URL

    private init() {
        netURL = Predict.directory.appendingPathComponent("nextsite.net")
        vocabURL = Predict.directory.appendingPathComponent("nextsite.vocab")
    }

    /// The gate: a net, earned, and the models allowed now.
    var acts: Bool { predictor != nil && extras["gate"] == 1 && Predict.modelsAllowed }
    var theta: Float { extras["theta"] ?? 0.95 }
    var score: NextSiteModel.Score { NextSiteModel.Score(extras: extras) }

    // MARK: Lifecycle

    /// From NavJournal's first use in Performance (and Predict.start, if the main session adds it).
    func attach() {
        guard !attached else { return }
        attached = true
        NavJournal.shared.onRecord { record in NextSiteNet.shared.journalRecorded(record) }
        Predict.onForget { NextSiteNet.shared.drop() }
        Predict.onModeChange { mode in
            if mode.learns { NextSiteNet.shared.load() } else { NextSiteNet.shared.drop() }
        }
    }

    private func drop() {
        token += 1
        predictor = nil
        extras = [:]
        workspace = nil
        loaded = false
        loading = false
        training = false
        newRows = 0
        totalRows = 0
        pendingTraining?.cancel()
        pendingTraining = nil
        cacheKey = nil
    }

    /// Reads the saved net and counts the journal's target rows it has not seen (a first
    /// Performance run with an old journal trains at once).
    func load() {
        guard NavJournal.enabled, !loaded, !loading else { return }
        loading = true
        let token = token
        let netURL = netURL, vocabURL = vocabURL
        NavJournal.shared.readAll { records in
            let saved = TinyNet.load(contentsOf: netURL, schemaVersion: NextSiteModel.schemaVersion, sizes: NextSiteModel.sizes)
            let vocab = (try? Data(contentsOf: vocabURL)).flatMap(NextSiteModel.Vocabulary.decode)
            let events = NextSiteModel.events(records)
            let unseen = NextSiteModel.unseen(events, extras: saved?.extras ?? [:]), total = events.count
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let service = NextSiteNet.shared
                    guard service.token == token else { return }
                    service.loading = false
                    service.loaded = true
                    if let saved, let vocab, saved.extras["vocabCheck"] == vocab.check {
                        // The gate by today's rule, not the one of the version that wrote the file.
                        var extras = saved.extras
                        extras["gate"] = NextSiteModel.Score(extras: extras).netEarned ? 1 : 0
                        service.install(NextSiteModel.Predictor(net: saved.net, vocab: vocab,
                                                                temperature: extras["temperature"] ?? 1,
                                                                otherHosts: TinyNet.count(extras["otherHosts"], fallback: 1)),
                                        extras: extras)
                    }
                    service.newRows = unseen
                    service.totalRows = total
                    service.considerTraining()
                }
            }
        }
    }

    private func install(_ predictor: NextSiteModel.Predictor, extras: [String: Float]) {
        self.predictor = predictor
        self.extras = extras
        workspace = TinyNet.Workspace(for: predictor.net)
        cacheKey = nil
    }

    private func journalRecorded(_ record: NavRecord) {
        cacheKey = nil
        if !loaded { load(); return }
        if NextSiteModel.context(of: record) != nil {
            newRows += 1
            totalRows += 1
            considerTraining()
        }
    }

    // MARK: Training

    /// Trains (debounced) once enough new target navigations are in. No idle or time-of-day
    /// rule (a training takes tens of milliseconds on a utility queue); never in Low Power Mode
    /// (it waits for it to end; the journal records meanwhile).
    private func considerTraining() {
        guard loaded, !training, NavJournal.enabled else { return }
        guard Predict.mayTrain else { Predict.afterLowPower("nextsite") { NextSiteNet.shared.considerTraining() }; return }
        let needed = predictor == nil ? 1 : timings.minNewRows
        guard newRows >= needed, totalRows >= NextSiteModel.minRows else { return }
        pendingTraining?.cancel()
        let item = DispatchWorkItem { MainActor.assumeIsolated { NextSiteNet.shared.startTraining(nil) } }
        pendingTraining = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timings.debounce, execute: item)
    }

    /// Self-tests: called with each training's outcome (nil: too few rows).
    var onTrained: (@MainActor (NextSiteModel.Outcome?) -> Void)?

    private func startTraining(_ completion: (@MainActor (NextSiteModel.Outcome?) -> Void)?) {
        pendingTraining = nil
        guard !training, NavJournal.enabled else { completion?(nil); return }
        if completion == nil, !Predict.mayTrain {   // went into Low Power Mode during the debounce
            Predict.afterLowPower("nextsite") { NextSiteNet.shared.considerTraining() }
            return
        }
        training = true
        let token = token
        let current = predictor, currentExtras = extras
        let at = now().timeIntervalSinceReferenceDate
        let netURL = netURL, vocabURL = vocabURL
        let journal = NavJournal.shared
        let asked = journal.generation
        let startedRows = newRows
        journal.readAll { records in
            // On the journal's queue: one training at a time, after every queued write.
            let events = NextSiteModel.events(records)
            let fresh = NextSiteModel.unseen(events, extras: currentExtras)
            let schema = NextSiteModel.schemaVersion
            let vocab = current?.vocab ?? NextSiteModel.chooseVocabulary(records, previous: nil, now: at)
            let limit = Trainer.Feedback.rowLimit(newRows: fresh, current: current?.net, extras: currentExtras)
            let samples = NextSiteModel.samples(events, vocab: vocab, limit: limit)
            let objective = Trainer.Objective.rows(Trainer.softmaxClass(width: NextSiteModel.classes))
            var feedback = Trainer.Feedback(samples, newRows: fresh, current: current?.net, extras: currentExtras,
                                            objective: objective, weight: 1)
            var score = NextSiteModel.Score(extras: currentExtras)
            if let current {
                score.add(NextSiteModel.score(current, events: events, after: -.infinity, fromIndex: events.count - fresh))
            }
            var outcome: NextSiteModel.Outcome?
            var checkpoint: TinyNet?
            if feedback.consolidate {
                let base = feedback.checkpoint(netURL, schema: schema, sizes: NextSiteModel.sizes)
                let prior = base.map { NextSiteModel.Predictor(net: $0, vocab: vocab, temperature: 1, otherHosts: 1) }
                outcome = NextSiteModel.train(records, current: prior, currentExtras: currentExtras, now: at)
                checkpoint = outcome?.predictor.net
            } else if let current {
                outcome = NextSiteModel.Outcome(predictor: current, adopted: true, extras: currentExtras,
                                                score: score, rows: events.count, epochs: 0)
            }
            if let fit = outcome {
                let p = fit.predictor
                var extras = fit.extras
                if current == nil { score = fit.score }
                extras.merge(score.extras) { _, value in value }
                extras["gate"] = score.netEarned ? 1 : 0
                NextSiteModel.markSeen(events, extras: &extras)
                // Never use indices from the old vocabulary to train a new one.
                if p.vocab != vocab { feedback.samples = NextSiteModel.samples(events, vocab: p.vocab) }
                let live = feedback.update(p.net, extras: &extras)
                let predictor = NextSiteModel.Predictor(net: live, vocab: p.vocab, temperature: p.temperature, otherHosts: p.otherHosts)
                outcome = NextSiteModel.Outcome(predictor: predictor, adopted: fit.adopted, extras: extras,
                                                score: score, rows: events.count, epochs: fit.epochs)
            }
            var written = false
            if let outcome {
                journal.whenCurrent(asked) {
                    // The vocabulary only changes at a full fit; its file then goes first.
                    let vocab = outcome.predictor.vocab
                    guard vocab == current?.vocab || (try? vocab.encoded().write(to: vocabURL, options: .atomic)) != nil,
                          (try? outcome.predictor.net.write(to: netURL, schemaVersion: schema,
                              sampleCount: UInt64(outcome.rows), extras: outcome.extras)) != nil else { return }
                    if let checkpoint { feedback.saveCheckpoint(checkpoint, to: netURL, schema: schema) }
                    written = true
                }
            }
            let kept = written ? outcome : nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let service = NextSiteNet.shared
                    guard service.token == token else { completion?(nil); return }
                    service.training = false
                    if let kept {
                        service.install(kept.predictor, extras: kept.extras)
                        service.newRows = max(0, service.newRows - startedRows)
                        service.totalRows = max(service.totalRows, kept.rows)
                    }
                    service.onTrained?(kept)
                    completion?(kept)
                    if kept != nil { service.considerTraining() }
                }
            }
        }
    }

    // MARK: Answers

    /// The probabilities for a context now (cached per 10-minute slot and last two hosts).
    private func probabilities(_ context: NextSiteModel.Context) -> [Float]? {
        guard acts, let predictor, let workspace else { return nil }
        let journal = NavJournal.shared
        let date = now()
        let localTime = date.timeIntervalSinceReferenceDate + TimeInterval(TimeZone.current.secondsFromGMT(for: date))
        let last = journal.recentHosts.first ?? 0
        let last2 = journal.recentHosts.count > 1 ? journal.recentHosts[1] : 0
        let key = CacheKey(slot: Int(localTime / 600), context: context.rawValue, last: last, last2: last2)
        if key == cacheKey { return cached }
        let event = NextSiteModel.Event(time: date.timeIntervalSinceReferenceDate, localTime: localTime, host: 0,
                                        context: context, gap: journal.lastRecordAt.map { date.timeIntervalSince($0) },
                                        last: last, last2: last2)
        NextSiteModel.features(event, vocab: predictor.vocab, into: workspace.input.baseAddress!)
        predictor.net.predict(workspace)
        NextSiteModel.softmax(workspace.output.baseAddress!, temperature: predictor.temperature)
        cached = Array(workspace.output.prefix(NextSiteModel.classes))
        cacheKey = key
        return cached
    }

    /// P(the next navigation the user starts in the bar goes to `bareHost`), for the search
    /// ranker. `fromNewTab`: the bar belongs to a new tab page (or an empty tab); otherwise the
    /// tab shows a page. Nil before the net has earned it (or before the salt is read).
    func prior(forHost bareHost: String, fromNewTab: Bool = false) -> Float? {
        guard let salt = NavJournal.shared.salt, let predictor,
              let p = probabilities(fromNewTab ? .newTab : .typed) else { return nil }
        let host = bareHost.hasPrefix("www.") ? String(bareHost.dropFirst(4)) : bareHost
        return predictor.probability(of: PredictHash.hostKey(bareHost: host, salt: salt), in: p)
    }

    /// The page a new tab page shown now should load, with its probability; (nil, p) below θ,
    /// when the net has not earned it or the rule did better at this confidence ((nil, 0)), or
    /// when history has no URL for the host.
    /// NewTabPredictor.predict calls this first and falls back to its own scorer on nil.
    func newTabGuess(_ completion: @escaping @MainActor (URL?, Float) -> Void) {
        guard let salt = NavJournal.shared.salt, let predictor, let p = probabilities(.newTab),
              let best = predictor.ranked(p).first, score.netLeads(at: best.p) else { completion(nil, 0); return }
        guard PreloadTier(best.p) >= .connect else { completion(nil, best.p); return }
        let key = best.host, probability = best.p
        let fallback = NavJournal.shared.runURL(forHostKey: key)
        Self.resolve(hostKey: key, salt: salt) { url in
            MainActor.assumeIsolated { completion(url ?? fallback, (url ?? fallback) == nil ? 0 : probability) }
        }
    }

    /// The most visited URL on the host with `hostKey`: history's top sites (one best URL per
    /// host), else the most visited row among the newest 1,500. Completion on the main queue.
    nonisolated static func resolve(hostKey: UInt64, salt: UInt64, _ completion: @escaping @Sendable (URL?) -> Void) {
        let matches: @Sendable (URL) -> Bool = { NavJournal.isWeb($0) && PredictHash.hostKey($0, salt: salt) == hostKey }
        HistoryStore.shared.topSites(limit: 64) { top in
            if let hit = top.first(where: { matches($0.url) }) {
                DispatchQueue.main.async { completion(hit.url) }
                return
            }
            HistoryStore.shared.list(query: "", limit: 1_500, offset: 0) { rows in
                let hit = rows.filter { matches($0.url) }.max { $0.visits < $1.visits }
                DispatchQueue.main.async { completion(hit?.url) }
            }
        }
    }

    #if DEBUG
    /// Self-tests: train now (after queued journal writes), whatever the counts.
    func trainNowForTesting(_ completion: @escaping @MainActor (NextSiteModel.Outcome?) -> Void) {
        attach()
        loaded = true
        startTraining(completion)
    }
    var isTrainingForTesting: Bool { training }
    var newRowsForTesting: Int { newRows }
    #endif
}
