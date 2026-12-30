#if os(macOS)
import AppKit
#else
import UIKit   // the iOS app compiles this file unchanged otherwise (iOS/Kite/Predict)
#endif

/// Search prediction (docs/predictive-preload.md, "Net A: search ranker", "Lifetimes"): on
/// every change of the address bar's or command bar's candidates it decides which page to
/// load hidden (rules until Net A has earned its place, then Net A) and tells the
/// `Preloader` after the typing pause; at a commit it learns what the user opened.
///
/// Hooks (one line each, in the bars):
/// - `SearchPredictor.barChanged(rows, typed:, in:)`: the bar shows new rows for `typed`
///   (every stage: typed row, history, the engine's suggestions).
/// - `SearchPredictor.barCommitted(row, in:)`: the user opened `row` (Return, a click, the
///   inline completion), before the bar opens it.
/// - `SearchPredictor.barClosed(in:)`: the bar closed, lost focus or was reverted.
/// In Efficiency they cost one defaults read and nothing is created: no instance, no
/// observer, no timer, no file.
///
/// Per keystroke (main thread, no disk): the rows become candidates and their 24 features
/// (`SearchFeatures`), the rule scorer picks, Net A scores in Performance, and the decision
/// waits for the pause after the last keystroke (50 ms; 100 ms when a search results page
/// loads, typed text ≥ 2 characters). A new keystroke restarts the pause. The top 3 loadable
/// guesses load hidden, #4 and #5 get their connection opened; the guesses of the previous
/// text that are not in the new list go at once (`preloadPages`). Measured (SearchPredictSelfTest, debug build, M-series Mac, 10 candidates):
/// features + Net A's scores 63 µs; the whole hook per stage 115 µs (rules) / 149 µs
/// (with the net), no disk access.
///
/// At a commit: the candidate list of every distinct typed text of the session (at most 12:
/// the first 4 and the latest) becomes a weighted snapshot of sample rows (label 1 for what
/// was opened; short prefixes weigh more), appended off the main thread, after the live net
/// and the rules have been scored on it (the prequential record in the statistics, which opens
/// the gate); the statistics count the pick (written lazily, 5 s later). An abandoned bar (Esc,
/// blur) after ≥ 2 characters logs its snapshots with nothing opened, at half weight and at
/// most one for every two commits. Training (Balanced and Performance, on the I/O queue, one at a
/// time): 3 s after the 5th new commit, never regressing; the first one (no net yet) pretrains
/// on synthetic sessions from history (`SearchPretrain`). docs/predict-nets/net-a-search.md.
///
/// Never for private windows or agents' windows and tabs: no prediction, no statistics, no
/// samples.
@MainActor
final class SearchPredictor {
    private static var instance: SearchPredictor?
    static var shared: SearchPredictor {
        if let instance { return instance }
        let made = SearchPredictor()
        instance = made
        start()   // a bar was used before Predict.start
        return made
    }

    private static var observing = false
    /// The mode last seen: a switch to Performance trains once, a launch in it does not.
    private static var lastMode: PerformanceMode?

    /// At launch (Predict.start): without it a switch to Performance before the first use of a
    /// bar would go unnoticed. In Efficiency it only registers two closures.
    static func start() {
        guard !observing, !AgentHeadless.isHidden else { return }
        observing = true
        Predict.onForget { instance?.forget() }
        Predict.onModeChange { mode in
            let previous = lastMode
            lastMode = mode
            if mode.learns { shared.modeChanged(mode, from: previous) } else { instance?.modeChanged(mode, from: previous) }
        }
    }

    // MARK: Hooks

    /// Is the bar's text still being composed by an input method? (The bar's field editor is
    /// its window's first responder.) Self-tests replace it.
    static var isComposing: @MainActor () -> Bool = {
        #if os(macOS)
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
        #else
        false   // iOS: set by the address bar's glue
        #endif
    }

    static func barChanged(_ rows: [Suggestion], typed: String, in model: BrowserModel) {
        guard Predict.mode.learns else { return }
        start()   // started headless: registered now that the user is here
        // Text still being composed (an input method's marked text) is not what was typed:
        // nothing loads for it and nothing is logged.
        if isComposing() {
            instance?.cancelPause?()
            instance?.cancelPause = nil
            return
        }
        shared.update(rows, typed: typed, in: model)
    }

    static func barCommitted(_ row: Suggestion?, in model: BrowserModel) {
        // The navigation journal: what the selected tab (or the new tab it opens) loads next was
        // typed, a picked row or Return on the text alone.
        if row?.kind != .command, row?.kind != .openTab, let tab = model.selectedTab, NavJournal.mayRecord(tab: tab, in: model) { NavJournal.shared.expect(.typed, tabID: tab.id) }
        guard Predict.mode.learns, let instance else { return }
        instance.commit(row, in: model)
    }

    static func barClosed(in model: BrowserModel) {
        instance?.close(in: model)
    }

    /// A bar opened (`SuggestionEngine.barOpened`): the statistics load now rather than at the
    /// first keystroke, so the first rows can be ranked by them.
    static func barOpened(in model: BrowserModel) {
        guard Predict.collects, mayPredict(in: model) else { return }
        shared.ensureLoaded()
    }

    /// The prefix → pick statistics for ordering `model`'s bar rows (`SuggestionRanking`): nil
    /// in Efficiency (nothing is loaded there; Balanced orders by them like Performance), before they load, and for private and agents'
    /// windows. Read only: ranking never counts anything. A copy-on-write value, read off the
    /// main thread.
    static func pickStats(in model: BrowserModel) -> SearchPredictorStats? {
        guard Predict.mode.learns, let stats = instance?.stats, !model.isPrivate, mayPredict(in: model) else { return nil }
        return stats
    }

    // MARK: Hooks for other parts

    /// The next-site net's prior for a bare host (lowercased, no "www."): 0…1, nil when it has
    /// none. Net A's features 27 (the prior) and 28 (1: there is one); unset, both are 0. Asked
    /// once per host per typing session, on the main thread.
    static var sitePrior: (@MainActor (String) -> Float?)?

    /// The calibrated probability that the user opens `url` from the bar's latest candidate
    /// list (the current typing session's newest snapshot), by the live net whether or not it
    /// ranks yet. Nil: not Performance, no session, no net, or `url` is not a candidate. The
    /// first ask after a keystroke scores the list (~1 µs per candidate in a release build);
    /// later asks read the cached scores.
    static func probability(for url: URL) -> Float? {
        guard Predict.mode == .performance, let instance else { return nil }
        return instance.probability(for: url)
    }

    /// The pretraining's hosts: the most visited in history (on the history queue). Self-tests
    /// replace it.
    static var historySites: @MainActor (@escaping @Sendable ([SearchPretrain.Site]) -> Void) -> Void = { completion in
        HistoryStore.shared.topSites(limit: SearchPretrain.maxSites) { entries in
            completion(entries.compactMap { entry in
                entry.url.host.map { SearchPretrain.Site(host: $0, visits: entry.visits, lastVisit: entry.lastVisit) }
            })
        }
    }

    // MARK: Settings the self-test changes

    struct Timings {
        /// The pause after the last keystroke before a page / a search results page loads hidden.
        /// 50 ms: long enough for the history stage of the same keystroke to come in (the
        /// typed row alone never loads a page). The typing bench (SearchPredictSelfTest) with 150
        /// ms: Return found the page loading in 79 % of commits, 166 ms saved per commit (600 ms
        /// page); with 50 ms 81 %, 239 ms, for 3 % more hidden loads.
        var pagePause: [PerformanceMode: TimeInterval] = [.performance: 0]   // no waiting since Dec 11 (was 50 ms)
        var searchPause: [PerformanceMode: TimeInterval] = [.performance: 0]   // (was 100 ms)
        /// Statistics are written this long after the commit that changed them.
        var statsWriteDelay: TimeInterval = 5
        var trainingInterval: TimeInterval = 24 * 3_600
        var minNewRows = 100
        var idleBeforeTraining: TimeInterval = 60
    }
    var timings = Timings()

    /// When Net A trains (docs/predict-nets/net-a-search.md, "Training"): a training takes
    /// ~50 ms on the I/O queue, so it runs whenever enough new commits are in.
    struct Learning {
        /// New commits (abandoned sessions not counted) that make a training due: every one
        /// (the owner's rule, Dec 11: learn from each pick at once; it was 5).
        var minNewCommits = 1
        /// No wait (was 3 s): one training at a time, and commits that come in while it runs
        /// start the next one as soon as it ends.
        var debounce: TimeInterval = 0
        /// New rows not trained on (an earlier run's) that make a training due at launch.
        var minNewRows = 1
        /// Self-tests turn it off to keep a net they wrote in place.
        var automatic = true
    }
    var learning = Learning()

    /// What the predictor reaches outside itself.
    struct Environment {
        /// URLs best first, whether each loads hidden, whether each is a search results page.
        var preloadPages: @MainActor ([URL], BrowserModel, [Bool], [Bool]) -> Void
        var typingEnded: @MainActor (BrowserModel) -> Void
        /// The bar is opening a row (after `typingEnded`): a page it loaded is adopted now or never.
        var committed: @MainActor (BrowserModel) -> Void = { _ in }
        /// Runs `work` after `delay` seconds; returns a cancel.
        var schedule: @MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> @MainActor () -> Void
        var now: @MainActor () -> Date
        /// Seconds since the user's last keyboard or mouse input (any app).
        var idleSeconds: @MainActor () -> TimeInterval
        var lowPower: @MainActor () -> Bool

        static var live: Environment {
            Environment(
                preloadPages: { urls, model, loads, searches in
                    #if os(macOS)
                    // Only the winning model may drive admission. Shadow scores are for evaluation.
                    var scores = SearchPredictor.instance?.acted.probabilities ?? []
                    if scores.isEmpty {
                        // Cold start: warm backups and spend at most one slot on the rule's first eligible choice.
                        let first = loads.firstIndex(of: true)
                        scores = urls.indices.map { $0 == first ? 0.5 : 0.1 }
                    }
                    Preloader.shared.preloadPages(urls, in: model, load: loads, searches: searches, probabilities: scores)
                    #else
                    Preloader.shared.preloadPages(urls, in: model, load: loads, searches: searches)
                    #endif
                },
                typingEnded: { Preloader.shared.typingEnded(in: $0) },
                committed: { Preloader.shared.committed(in: $0) },
                schedule: { delay, work in
                    let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
                    return { item.cancel() }
                },
                now: { Date() },
                idleSeconds: {
                    #if os(macOS)
                    CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
                    #else
                    0
                    #endif
                },
                lowPower: { ProcessInfo.processInfo.isLowPowerModeEnabled })
        }
    }
    var environment = Environment.live

    private let files: SearchPredictorFiles

    private init() {
        files = SearchPredictorFiles(directory: Predict.directory)
    }

    // MARK: Rules 2 and 3

    static func mayPredict(in model: BrowserModel) -> Bool {
        guard !model.isPrivate, !AgentHeadless.isAgentModel(model) else { return false }
        if let tab = model.selectedTab, tab.agentClient != nil || model.isAgentTab(tab) { return false }
        #if os(macOS)
        let controller = (NSApp.delegate as? AppDelegate)?.windows.first { $0.model === model }
        return !AgentHeadless.isHiddenWindow(controller?.window)
        #else
        return true
        #endif
    }

    // MARK: State loaded from the files

    private var stats: SearchPredictorStats?
    private var statsLoading = false
    private var statsDirty = false
    private var cancelStatsWrite: (@MainActor () -> Void)?
    /// Picks made while the statistics were still loading.
    private var pendingPicks: [(key: String, prefixes: [String], time: SearchTime)] = []

    private(set) var net: TinyNet?
    private(set) var netExtras: [String: Float] = [:]
    private var netRequested = false
    /// The stored net (if any) is in: a training before that would start from nothing and
    /// replace it unchecked.
    private var netLoaded = false
    private var workspace: TinyNet.Workspace?
    /// Rows ever appended (nil until known), at the last training, and when that was.
    private(set) var rowsTotal: Int?
    private var rowsAtTraining = 0
    private var trainedAt: Date?
    private var training = false
    private var trainingForced = false
    private var cancelTraining: (@MainActor () -> Void)?
    /// Commits logged and not yet seen by a training (in memory).
    private var newCommits = 0
    /// A first training (no net) was tried: if it gave nothing, wait for new commits.
    private var pretrainTried = false
    /// How long the last training took on the I/O queue (reading, synthetic rows, training,
    /// calibration, writing).
    private(set) var lastTrainingSeconds: TimeInterval?
    /// Bumped whenever loaded state is dropped (all of it / the net): answers to older loads
    /// and trainings are ignored.
    private var stateToken = 0
    private var netToken = 0

    /// Net A ranks: loaded, the gate open, and the models allowed now.
    var netRanks: Bool { net != nil && gateOpen && Predict.modelsAllowed }
    /// The prequential gate: the live nets' recent top-1 above the rules' on the same real
    /// commits (closed while the statistics load).
    var gateOpen: Bool {
        #if DEBUG
        if let gateForTesting { return gateForTesting }
        #endif
        return stats?.prequential.gateOpen ?? false
    }
    #if DEBUG
    /// Self-tests: open (true) or close (false) the gate whatever the record says.
    var gateForTesting: Bool?
    #endif
    var theta: Float { netExtras["theta"] ?? SearchNet.defaultTheta }
    /// Platt scaling of the net's listwise probabilities (`SearchNet.calibrated`).
    private var plattA: Float { netExtras["a"] ?? 1 }
    private var plattB: Float { netExtras["b"] ?? 0 }

    private func ensureLoaded() {
        let token = stateToken
        if stats == nil, !statsLoading {
            statsLoading = true
            files.loadStats { loaded in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self = SearchPredictor.instance, self.stateToken == token else { return }
                        self.statsLoading = false
                        guard let loaded else { return }
                        self.stats = loaded
                        let picks = self.pendingPicks
                        self.pendingPicks = []
                        for pick in picks { self.stats?.recordPick(pick.key, prefixes: pick.prefixes, time: pick.time) }
                        if !picks.isEmpty { self.statsChanged() }
                    }
                }
            }
        }
        if Predict.mode.learns, !netRequested {
            netRequested = true
            let netToken = netToken
            files.loadNet { saved, total in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self = SearchPredictor.instance, self.stateToken == token, self.netToken == netToken,
                              Predict.mode.learns else { return }
                        self.install(saved)
                        self.netLoaded = true
                        if let total { self.rowsTotal = total }
                        // No net (a first Performance run, or schema 1's): the next training pretrains.
                        self.considerTraining()
                    }
                }
            }
        }
    }

    private func install(_ saved: TinyNet.Saved?) {
        net = saved?.net
        netExtras = saved?.extras ?? [:]
        workspace = saved.map { TinyNet.Workspace(for: $0.net) }
        rowsAtTraining = saved?.samples ?? 0
        trainedAt = netExtras["trainedAt"].map { Date(timeIntervalSinceReferenceDate: TimeInterval($0) * 86_400) }
    }

    /// Efficiency, or a forget: nothing loaded stays in memory. A training still running is
    /// ignored when it ends (its file write too, after a forget: SearchPredictorFiles).
    private func dropState() {
        stateToken += 1
        training = false
        stats = nil
        statsLoading = false
        statsDirty = false
        cancelStatsWrite?()
        cancelStatsWrite = nil
        pendingPicks = []
        dropNet()
        rowsTotal = nil
        newCommits = 0
    }

    private func dropNet() {
        netToken += 1
        net = nil
        netExtras = [:]
        workspace = nil
        netRequested = false
        netLoaded = false
        rowsAtTraining = 0
        trainedAt = nil
        trainingForced = false
        pretrainTried = false
        cancelTraining?()
        cancelTraining = nil
    }

    private func modeChanged(_ mode: PerformanceMode, from previous: PerformanceMode?) {
        switch mode {
        case .efficiency:
            endSession(typingEnded: false)
            flushStats()
            dropState()
        case .balanced, .performance:
            if let previous, !previous.learns { trainingForced = true }
            ensureLoaded()
            considerTraining()
        }
    }

    private func forget() {
        endSession(typingEnded: false)
        files.invalidate()
        dropState()
    }

    // MARK: Typing session

    /// One snapshot: a distinct typed text's latest candidate list.
    private struct Snapshot {
        let typed: String
        var keys: [String]
        var features: [Float]
        var ruleTop: Int?
        /// The candidates' URLs (`probability(for:)`).
        var urls: [URL] = []
        /// The live net's listwise probabilities, raw and calibrated (scored when first asked).
        var raw: [Float]?
        var calibrated: [Float]?
    }

    /// What reaches the Preloader: up to 5 URLs best first, which load hidden (the top 3 that
    /// may), which are search results pages, and the pause it waits for.
    struct Decision: Equatable {
        var urls: [URL] = []
        var loads: [Bool] = []
        var searches: [Bool] = []
        var probabilities: [Float] = []
        var pause: TimeInterval = 0
        /// #1 loads / is a search results page.
        var loadFirst: Bool { loads.first ?? false }
        var isSearch: Bool { searches.first ?? false }
    }

    static let maxURLs = 5
    static let maxLoads = 3

    private weak var sessionModel: BrowserModel?
    private var snapshots: [Snapshot] = []
    /// ≤ 8-character prefixes typed this session (the statistics' prefix → pick), at most 16.
    private var prefixes: [String] = []
    private var lastTyped: String?
    private var keystroke = Date.distantPast
    private(set) var decision: Decision?
    private var acted = Decision()
    /// The typed text the last call to the engine was for.
    private var actedTyped: String?
    private var requested = false
    #if os(macOS)
    // Keep only this bar session's admitted guesses. A technical drop cannot add a penalty.
    private var loadedGuesses = Set<URL>()
    static func preloaded(_ url: URL, in model: BrowserModel, excluded: Bool) {
        guard let instance, instance.sessionModel === model else { return }
        if excluded { instance.loadedGuesses.remove(url) } else { instance.loadedGuesses.insert(url) }
    }
    #endif
    private var cancelPause: (@MainActor () -> Void)?
    private let urlParts = SearchFeatures.URLParts()
    /// Self-tests: the delay the last decision waits for (0: acted at once).
    private(set) var lastPause: TimeInterval = 0
    /// Self-tests: the last candidates' probabilities (the net ranked; else empty).
    private(set) var lastProbabilities: [Float] = []

    /// Snapshots kept per session: the first `keptFirst` (the short prefixes, where a right
    /// guess saves the most) and the latest.
    static let maxSnapshots = 12
    static let keptFirst = 4
    static let maxPrefixes = 16

    private func update(_ rows: [Suggestion], typed raw: String, in model: BrowserModel) {
        // Collected also when preloading is off for now (Low Power Mode…): `act` loads nothing then.
        guard Predict.collects, Self.mayPredict(in: model) else { return }
        ensureLoaded()
        if let current = sessionModel, current !== model { endSession(typingEnded: true) }
        sessionModel = model
        let typed = SearchFeatures.Typed(raw)
        // The text was deleted: what was typed before is no part of what the user picks next.
        guard !typed.text.isEmpty else { endSession(typingEnded: true); return }
        let now = environment.now()
        if typed.text != lastTyped {
            lastTyped = typed.text
            keystroke = now
        }
        let candidates = SearchFeatures.candidates(from: rows, typed: typed, urls: urlParts)
        let time = SearchTime(now)
        let width = SearchFeatures.count
        var features = [Float](repeating: 0, count: candidates.count * width)
        let prefixTotal = stats.map { $0.values($0.key(.prefix, typed.prefix), day: time.day)[0] } ?? 0
        let tabHost = model.selectedTab?.url.map(SearchFeatures.bareHost)
        features.withUnsafeMutableBufferPointer { buffer in
            for (i, candidate) in candidates.enumerated() {
                SearchFeatures.fill(buffer.baseAddress! + i * width, candidate, typed: typed, time: time, now: now,
                                    tabHost: tabHost, stats: stats, prefixTotal: prefixTotal)
            }
        }
        let rules = SearchFeatures.rules(candidates, typed: typed)
        remember(Snapshot(typed: typed.text, keys: candidates.map(\.key), features: features, ruleTop: rules.top))
        if !typed.prefix.isEmpty, !prefixes.contains(typed.prefix), prefixes.count < Self.maxPrefixes { prefixes.append(typed.prefix) }
        let decision = decide(candidates, features: features, rules: rules, typed: typed)
        self.decision = decision
        cancelPause?()
        cancelPause = nil
        let delay = max(0, decision.pause - now.timeIntervalSince(keystroke))
        lastPause = delay
        if delay == 0 {
            act()
        } else {
            cancelPause = environment.schedule(delay) { [weak self] in
                self?.cancelPause = nil
                self?.act()
            }
        }
    }

    private func remember(_ snapshot: Snapshot) {
        var snapshot = snapshot
        if urlParts.latest.count == snapshot.keys.count { snapshot.urls = urlParts.latest }
        urlParts.noteTop(snapshot.ruleTop.map { snapshot.keys[$0] }, typed: snapshot.typed)
        if snapshots.last?.typed == snapshot.typed {
            snapshots[snapshots.count - 1] = snapshot
            return
        }
        snapshots.removeAll { $0.typed == snapshot.typed }
        snapshots.append(snapshot)
        if snapshots.count > Self.maxSnapshots { snapshots.remove(at: Self.keptFirst) }
    }

    // MARK: Scores

    /// The candidates' listwise probabilities by `net`, raw and calibrated.
    private func scores(_ features: [Float], count: Int, net: TinyNet, workspace: TinyNet.Workspace) -> (raw: [Float], calibrated: [Float]) {
        guard count > 0, features.count >= count * SearchFeatures.count else { return ([], []) }
        var raw = [Float](repeating: 0, count: count)
        features.withUnsafeBufferPointer { buffer in
            for i in 0..<count {
                workspace.input.baseAddress!.update(from: buffer.baseAddress! + i * SearchFeatures.count, count: SearchFeatures.count)
                net.predict(workspace)
                raw[i] = workspace.output[0]
            }
        }
        raw.withUnsafeMutableBufferPointer { SearchNet.listwise($0.baseAddress!, count: count) }
        let a = plattA, b = plattB
        return (raw, raw.map { SearchNet.calibrated($0, a: a, b: b) })
    }

    /// Snapshot `index` scored by the live net (cached on it); nil without a net.
    private func score(_ index: Int) -> (raw: [Float], calibrated: [Float])? {
        if let raw = snapshots[index].raw, let calibrated = snapshots[index].calibrated { return (raw, calibrated) }
        guard let net, let workspace else { return nil }
        let result = scores(snapshots[index].features, count: snapshots[index].keys.count, net: net, workspace: workspace)
        snapshots[index].raw = result.raw
        snapshots[index].calibrated = result.calibrated
        return result
    }

    /// `decide`'s scores: the calibrated probabilities of the candidates with `features` (the
    /// snapshot just remembered: its cache is used and filled).
    private func netProbabilities(_ features: [Float], count: Int, net: TinyNet, workspace: TinyNet.Workspace) -> [Float] {
        if let last = snapshots.indices.last, snapshots[last].keys.count == count, snapshots[last].features == features,
           let scored = score(last) {
            return scored.calibrated
        }
        return scores(features, count: count, net: net, workspace: workspace).calibrated
    }

    private func probability(for url: URL) -> Float? {
        guard sessionModel != nil, let last = snapshots.indices.last else { return nil }
        let urls = snapshots[last].urls
        let text = url.absoluteString
        guard let index = urls.firstIndex(where: { $0.absoluteString == text })
                ?? urls.firstIndex(where: { SearchFeatures.urlKey($0) == SearchFeatures.urlKey(url) }),
              let scored = score(last), index < scored.calibrated.count else { return nil }
        return scored.calibrated[index]
    }

    /// Ranks and decides (docs "Decision"). The net ranks once its gate is open; otherwise the
    /// rules do (their #2 and #3 still get their connection opened).
    private func decide(_ candidates: [SearchFeatures.Candidate], features: [Float],
                        rules: SearchFeatures.RuleChoice, typed: SearchFeatures.Typed) -> Decision {
        let mode = Predict.mode
        var decision = Decision()
        lastProbabilities = []
        if mode.preloads, netRanks, let net, let workspace, !candidates.isEmpty {
            let probabilities = netProbabilities(features, count: candidates.count, net: net, workspace: workspace)
            lastProbabilities = probabilities
            let order = candidates.indices.sorted { probabilities[$0] > probabilities[$1] || (probabilities[$0] == probabilities[$1] && $0 < $1) }
            fill(&decision, order: order, candidates: candidates, typed: typed, probabilities: probabilities)
        } else if mode.preloads {
            fill(&decision, order: rules.order, candidates: candidates, typed: typed)
        }
        // All qualifying choices use the same delay (zero in production).
        let pauses = decision.loadFirst && decision.isSearch ? timings.searchPause : timings.pagePause
        decision.pause = pauses[mode] ?? 0
        return decision
    }

    /// The decision from a ranking: #1 and the next preloadable candidates up to `maxURLs`; the
    /// first `maxLoads` load when they may: a typed-but-unvisited URL never does (half-typed hosts
    /// are real, different sites), a search results page from 2 characters.
    private func fill(_ decision: inout Decision, order: [Int], candidates: [SearchFeatures.Candidate], typed: SearchFeatures.Typed, probabilities: [Float] = []) {
        for index in order where decision.urls.count < Self.maxURLs {
            let candidate = candidates[index]
            guard candidate.preloadable || decision.urls.isEmpty,
                  !decision.urls.contains(where: { $0.absoluteString == candidate.url.absoluteString }) else { continue }
            let loads = decision.urls.count < Self.maxLoads && candidate.preloadable && candidate.kind != .typedURL
                && (!candidate.kind.isSearch || typed.length >= 2)
            if !probabilities.isEmpty { decision.probabilities.append(probabilities[index]) }
            decision.urls.append(candidate.url)
            decision.loads.append(loads)
            decision.searches.append(candidate.kind.isSearch)
        }
    }

    /// Calls the engine when the decision changed. A decision that loads nothing never
    /// replaces a page this session loads: results arrive in stages (the typed row before
    /// history), and a first stage without the history hit must not drop the page the second
    /// stage would load again; a different #1 or the bar closing ends it.
    private func act() {
        guard let decision, let model = sessionModel, Predict.allowed, Self.mayPredict(in: model) else { return }
        let typedChanged = lastTyped != actedTyped
        guard typedChanged || decision.urls != acted.urls || decision.loads != acted.loads || decision.searches != acted.searches
            || decision.probabilities != acted.probabilities else { return }
        // A later stage of the same text (history after the typed row) that loads nothing never
        // replaces what an earlier stage loaded; new text always does (the old guesses go at once).
        if !typedChanged, !decision.loads.contains(true), acted.loads.contains(true) { return }
        acted = decision
        actedTyped = lastTyped
        if decision.loads.contains(true) { requested = true }
        environment.preloadPages(decision.urls, model, decision.loads, decision.searches)
    }

    private func close(in model: BrowserModel) {
        guard sessionModel === model else { return }
        // Esc or blur after ≥ 2 characters: "nothing gets opened" is learned too (capped).
        if Predict.collects, Self.mayPredict(in: model), snapshots.contains(where: { $0.typed.count >= 2 }) {
            logSession(opened: nil)
        }
        endSession(typingEnded: true)
    }

    /// The bar is done (closed, committed, reverted): a page it asked for gets the engine's
    /// grace, the snapshots go.
    private func endSession(typingEnded: Bool) {
        cancelPause?()
        cancelPause = nil
        if typingEnded, requested, let model = sessionModel { environment.typingEnded(model) }
        sessionModel = nil
        urlParts.removeAll()
        snapshots = []
        prefixes = []
        lastTyped = nil
        decision = nil
        acted = Decision()
        actedTyped = nil
        requested = false
        #if os(macOS)
        loadedGuesses.removeAll()
        #endif
    }

    // MARK: Learning

    private func commit(_ row: Suggestion?, in model: BrowserModel) {
        guard sessionModel === model else { return }
        // After `typingEnded` (endSession, below): the page this session loaded gets a short grace.
        let loadedPage = requested
        defer { if loadedPage { environment.committed(model) } }
        guard Predict.collects, Self.mayPredict(in: model), let row, let key = SearchFeatures.key(for: row), !snapshots.isEmpty else {
            endSession(typingEnded: true)
            return
        }
        let time = SearchTime(environment.now())
        if stats != nil {
            stats?.recordPick(key, prefixes: prefixes, time: time)
            statsChanged()
        } else {
            pendingPicks.append((key, prefixes, time))
        }
        logSession(opened: key)
        endSession(typingEnded: true)
    }

    #if DEBUG
    /// Self-tests: each logged session's candidate keys per snapshot (in row order) and what
    /// was opened (nil: abandoned).
    var onLoggedForTesting: (@MainActor ([[String]], String?) -> Void)?
    #endif

    /// The session's snapshots become sample rows (`opened`: the key the user opened; nil: an
    /// abandoned bar, logged only while the cap allows). Before that the live net and the rules
    /// are scored on them (`SearchPredictorStats.Prequential`), so no training has seen them.
    private func logSession(opened key: String?) {
        let kept = snapshots.indices.filter { !snapshots[$0].keys.isEmpty }
        guard !kept.isEmpty else { return }
        let abandoned = key == nil
        #if os(macOS)
        let spent = !loadedGuesses.isEmpty
        #else
        let spent = false
        #endif
        if abandoned, !spent, stats?.prequential.mayLogAbandoned != true { return }
        let weights = SearchNet.weights(typedLengths: kept.map { snapshots[$0].typed.count },
                                        factor: abandoned && !spent ? SearchNet.abandonedWeight : 1)
        if stats != nil, net != nil {
            var scored: [SearchPredictorStats.Prequential.Snapshot] = []
            for (k, index) in kept.enumerated() {
                guard let result = score(index), !result.raw.isEmpty else { continue }
                let snapshot = snapshots[index]
                let mayLoad = SearchNet.argmax(result.raw).map { top in
                    snapshot.features.withUnsafeBufferPointer { SearchNet.mayLoad($0.baseAddress! + top * SearchFeatures.count) }
                } ?? false
                scored.append(.init(raw: result.raw, calibrated: result.calibrated, label: key.flatMap { snapshot.keys.firstIndex(of: $0) },
                                    ruleTop: snapshot.ruleTop, weight: weights[k], topMayLoad: mayLoad))
            }
            stats?.prequential.record(scored, abandoned: abandoned)
        }
        if stats != nil {
            stats?.prequential.noteLogged(abandoned: abandoned)
            statsChanged()
        }
        // Counted now, not when the append lands: a training queued after this append reads it.
        #if os(macOS)
        PreloadMetrics.feedback("search", abandoned ? "none" : "opened")
        if spent {
            let matched = kept.contains { i in
                guard let key, let j = snapshots[i].keys.firstIndex(of: key), snapshots[i].urls.indices.contains(j) else { return false }
                return loadedGuesses.contains(snapshots[i].urls[j])
            }
            // A guess of another page of the site the user opened: Preloader.hostToAdopt takes it on there.
            let sameSite = !matched && kept.contains { i in
                guard let key, let j = snapshots[i].keys.firstIndex(of: key), snapshots[i].urls.indices.contains(j) else { return false }
                let opened = snapshots[i].urls[j]
                return !Preloader.isSearchResults(opened) && loadedGuesses.contains { !Preloader.isSearchResults($0) && Preloader.sameBareHost($0, opened) }
            }
            PreloadMetrics.feedback("search", matched ? "guessMatched" : sameSite ? "guessSameSite" : "guessMissed")
        }
        #endif
        if !abandoned { newCommits += 1 }
        let width = SearchNet.width
        var rows: [Float] = []
        rows.reserveCapacity(kept.reduce(0) { $0 + snapshots[$1].keys.count } * width)
        var counts: [Int] = []
        for (k, index) in kept.enumerated() {
            let snapshot = snapshots[index]
            for (i, candidateKey) in snapshot.keys.enumerated() {
                rows.append(contentsOf: snapshot.features[(i * SearchFeatures.count)..<((i + 1) * SearchFeatures.count)])
                rows.append(candidateKey == key ? 1 : 0)
                rows.append(0)   // group: filled when appended
                rows.append(snapshot.ruleTop == i ? 1 : 0)
                rows.append(0)   // commit: filled when appended
                rows.append(weights[k])
            }
            counts.append(snapshot.keys.count)
        }
        #if DEBUG
        onLoggedForTesting?(kept.map { snapshots[$0].keys }, key)
        #endif
        let token = stateToken
        files.append(rows, snapshots: counts) { total in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self = SearchPredictor.instance, self.stateToken == token, let total else { return }
                    self.rowsTotal = total
                    self.considerTraining()
                }
            }
        }
    }

    private func statsChanged() {
        statsDirty = true
        guard cancelStatsWrite == nil else { return }
        cancelStatsWrite = environment.schedule(timings.statsWriteDelay) { [weak self] in
            self?.cancelStatsWrite = nil
            self?.flushStats()
        }
    }

    private func flushStats() {
        cancelStatsWrite?()
        cancelStatsWrite = nil
        guard statsDirty, let stats else { return }
        statsDirty = false
        files.writeStats(stats)
    }

    /// Quit / update handoff: writes debounced stats and drains every queued sample and net write.
    static func flushForQuit() {
        guard let instance else { return }
        instance.flushStats()
        if !instance.pendingPicks.isEmpty {
            let picks = instance.pendingPicks
            instance.pendingPicks = []
            instance.files.mergeAndWritePendingPicksSync(picks)
        }
        instance.files.flushSync()
    }

    // MARK: Training

    enum TrainingDecision: Equatable {
        case off, notDue, running, start
    }

    /// docs/predict-nets/net-a-search.md "Training": Balanced and Performance, one at a time; the first
    /// (no net yet) at once, then after `Learning.minNewCommits` new commits (or
    /// `minNewRows` rows from an earlier run), and once when the mode switches from Efficiency to a learning mode
    /// with anything new. No idle, Low Power or heat condition: a training costs ~50 ms on the
    /// utility queue.
    func trainingDecision() -> TrainingDecision {
        guard Predict.mode.learns, !AgentHeadless.isHidden else { return .off }
        guard !training else { return .running }
        guard netLoaded else { return .notDue }
        if net == nil, !pretrainTried { return .start }
        guard let rows = rowsTotal else { return .notDue }
        let newRows = rows >= rowsAtTraining ? rows - rowsAtTraining : rows
        if trainingForced { return newRows > 0 ? .start : .notDue }
        return newCommits >= learning.minNewCommits || newRows >= learning.minNewRows ? .start : .notDue
    }

    /// Self-tests: called with each training's outcome (nil: nothing trained).
    var onTrained: (@MainActor (SearchNet.Outcome?) -> Void)?

    /// Starts a due training after the debounce (one pending at a time: the commits of a burst
    /// join it).
    func considerTraining() {
        guard netLoaded, learning.automatic, cancelTraining == nil, trainingDecision() == .start else { return }
        guard Predict.mayTrain else { Predict.afterLowPower("search") { SearchPredictor.instance?.considerTraining() }; return }
        guard learning.debounce > 0 else { startTraining(); return }
        cancelTraining = environment.schedule(learning.debounce) { [weak self] in
            guard let self else { return }
            self.cancelTraining = nil
            guard Predict.mayTrain else { Predict.afterLowPower("search") { SearchPredictor.instance?.considerTraining() }; return }
            if self.trainingDecision() == .start { self.startTraining() }
        }
    }

    #if DEBUG
    /// Self-tests: train now if anything is due, whatever `learning` says.
    func trainNowForTesting() {
        guard netLoaded, trainingDecision() == .start else { return }
        cancelTraining?()
        cancelTraining = nil
        startTraining()
    }
    #endif

    private func startTraining() {
        training = true
        trainingForced = false
        if net == nil { pretrainTried = true }
        let token = stateToken, netToken = netToken
        let now = environment.now()
        let current = net
        let commitsSeen = newCommits
        let prequential = stats?.prequential ?? .init()
        let files = files
        let asked = files.generationToken
        let previous = rowsAtTraining, prior = netExtras
        let getSites: @MainActor (@escaping @Sendable ([SearchPretrain.Site]) -> Void) -> Void =
            current == nil || Trainer.Feedback.due(newRows: (rowsTotal ?? 0) - previous, extras: prior)
                ? Self.historySites : { $0([]) }
        getSites { sites in
            files.train(current: current, previous: previous, prior: prior, sites: sites, prequential: prequential, now: now, asked: asked) { outcome, total, seconds in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self = SearchPredictor.instance, self.stateToken == token else { return }
                        self.training = false
                        guard self.netToken == netToken else { return }
                        self.lastTrainingSeconds = seconds
                        if let total {
                            self.rowsTotal = total
                            self.rowsAtTraining = total
                            self.trainedAt = now
                            self.newCommits = max(0, self.newCommits - commitsSeen)
                        }
                        if let outcome, Predict.mode.learns {
                            var extras = outcome.extras
                            extras["trainedAt"] = Float(now.timeIntervalSinceReferenceDate / 86_400)
                            self.net = outcome.net
                            self.netExtras = extras
                            self.workspace = TinyNet.Workspace(for: outcome.net)
                        }
                        self.onTrained?(outcome)
                        // Commits that came in meanwhile.
                        if outcome != nil { self.considerTraining() }
                    }
                }
            }
        }
    }

    #if DEBUG
    /// Self-tests: what the training schedule sees.
    var trainingStateForTesting: String {
        "\(trainingDecision()), \(newCommits) new commits, rows \(rowsTotal ?? -1) (\(rowsAtTraining) at the last training), forced \(trainingForced)"
    }
    static var existsForTesting: Bool { instance != nil }
    /// Self-tests: the statistics as loaded (nil while loading or in Efficiency).
    var statsForTesting: SearchPredictorStats? { stats }
    var filesForTesting: SearchPredictorFiles { files }
    /// Self-tests: write pending statistics now.
    func flushStatsForTesting() { flushStats() }
    /// Self-tests: reload the net file as at a mode switch.
    func reloadNetForTesting() { dropNet(); ensureLoaded() }
    #endif
}
