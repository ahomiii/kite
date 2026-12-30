import AppKit
import Network

/// Predictive preloading (docs/predictive-preload.md): the shared switchboard of the
/// feature. Everything that predicts or preloads asks `Predict.allowed` first, keeps
/// its files in `Predict.directory` and counts its outcomes in `Predict.stats`.
///
/// Parts (each in its own file in this folder):
/// - TinyNet / SampleStore / Trainer: the on-device neural-net core.
/// - Preloader: hidden page loads, their adoption by a tab, waking sleeping tabs.
/// - SearchPredictor: ranks address-bar candidates (rules until the net has earned its place, then the net).
/// - PointerPredictor: where the pointer will land in the tab strip / sidebar.
@MainActor
enum Predict {
    static var mode: PerformanceMode { Preferences.shared.performanceMode }

    /// Where the feature keeps what it learned (weights, samples, counts):
    /// <profile support folder>/Predict. Survives Efficiency mode; removed by `forget()`.
    static let directory: URL = {
        let url = AppPaths.support.appendingPathComponent("Predict", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    // MARK: The gate

    /// May anything be predicted or preloaded right now? False in Efficiency and Balanced, in
    /// Low Power Mode, when the Mac is hot, for a minute after a memory-pressure event,
    /// on a constrained or expensive network (Low Data Mode, a hotspot), in agents'
    /// headless runs and in benchmarks (unless KITE_BENCH_PREDICT=1).
    /// Callers add their own rules (private windows, URL safety: Preloader).
    static var allowed: Bool {
        guard mode.preloads, !disabledForRun else { return false }
        // Started headless and opened by the user since: the network is watched from now on.
        if pathMonitor == nil { updatePathMonitor() }
        let process = ProcessInfo.processInfo
        if process.isLowPowerModeEnabled { return false }
        if process.thermalState == .serious || process.thermalState == .critical { return false }
        if Date().timeIntervalSince(lastMemoryPressure) < memoryPressureCooldown { return false }
        if networkRestricted, !ignoresNetwork { return false }
        return true
    }

    /// The feature's self-tests load from a local server only, so a metered network (which
    /// would stop every one of them) is not a reason for them to stand still.
    #if DEBUG
    static var ignoresNetwork = false
    #else
    private static let ignoresNetwork = false
    #endif

    /// The nets may be consulted (Performance only), on top of `allowed`.
    static var modelsAllowed: Bool { allowed && mode.usesModels }

    // MARK: Switches (the owner's decision, Dec 11: both off)
    //
    // Code switches, not settings: flip the constant and rebuild. Turned off, each part stays in
    // the code and keeps collecting what it learns from.

    /// Debug comparison with the old cost-based policy. Production ranks without an admission cost.
    private static let slotLearningSwitch = false

    /// Sites that route their own links (pushState) stop getting same-origin link preloads. Off:
    /// such sites are still noted (`predict.spaOrigins`), but their links preload like any other's.
    private static let spaBanSwitch = false

    static var slotLearningEnabled: Bool {
        #if DEBUG
        if let slotLearningForTesting { return slotLearningForTesting }
        #endif
        return slotLearningSwitch
    }

    static var spaBanEnabled: Bool {
        #if DEBUG
        if let spaBanForTesting { return spaBanForTesting }
        #endif
        return spaBanSwitch
    }

    #if DEBUG
    /// Self-tests that exercise a switched-off part turn it on (nil: the defaults decide).
    static var slotLearningForTesting: Bool?
    static var spaBanForTesting: Bool?
    #endif

    // MARK: Collecting and training (the owner's rule, Dec 11)

    /// Training data is collected whenever a learning mode is on (Balanced and Performance):
    /// also in Low Power Mode, on a hot Mac, for the minute after memory pressure and on a
    /// metered network. Writing what the user opened costs nothing they would notice and spends
    /// no data; predicting and preloading still ask `allowed` (never true in Balanced).
    static var collects: Bool { mode.learns && !disabledForRun }

    /// Nets never train in Low Power Mode: a training that comes due waits until it ends
    /// (`afterLowPower`). Collecting goes on meanwhile.
    static var mayTrain: Bool { !ProcessInfo.processInfo.isLowPowerModeEnabled }

    private static var lowPowerWaiters: [String: @MainActor () -> Void] = [:]
    private static var powerObserver: NSObjectProtocol?

    /// Calls `retry` (once, the latest per `key`) when Low Power Mode ends; the caller checks
    /// again then what is due.
    static func afterLowPower(_ key: String, _ retry: @escaping @MainActor () -> Void) {
        lowPowerWaiters[key] = retry
        guard powerObserver == nil else { return }
        powerObserver = NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil,
                                                               queue: .main) { _ in
            MainActor.assumeIsolated {
                guard mayTrain, !lowPowerWaiters.isEmpty else { return }
                let waiting = lowPowerWaiters
                lowPowerWaiters = [:]
                for retry in waiting.values { retry() }
            }
        }
    }

    static let memoryPressureCooldown: TimeInterval = 60
    private static var lastMemoryPressure = Date.distantPast

    /// TabLifecycle.handleMemoryPressure: stop preloading for a while (the Preloader
    /// drops what it holds separately).
    static func noteMemoryPressure() { lastMemoryPressure = Date() }

    /// Headless agent runs (until the user opens Kite) and benchmarks.
    private static var disabledForRun: Bool { AgentHeadless.isHidden || benchDisabled }
    private static let benchDisabled = Bench.enabled && ProcessInfo.processInfo.environment["KITE_BENCH_PREDICT"] != "1"

    /// Low Data Mode or an expensive path (personal hotspot, cellular): never spend the
    /// user's data on guesses. Watched only while a preloading mode is on.
    private static var pathMonitor: NWPathMonitor?
    private static var networkRestricted = false

    private static func updatePathMonitor() {
        if mode.preloads, !disabledForRun {
            guard pathMonitor == nil else { return }
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                let restricted = path.isConstrained || path.isExpensive
                DispatchQueue.main.async { MainActor.assumeIsolated { setNetworkRestricted(restricted) } }
            }
            monitor.start(queue: .global(qos: .utility))
            pathMonitor = monitor
            // Low Power Mode and heat turn `allowed` off too: what is loaded ahead of time goes then.
            let center = NotificationCenter.default
            conditionObservers = [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange].map { name in
                center.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { conditionsChanged() } }
            }
        } else {
            pathMonitor?.cancel()
            pathMonitor = nil
            networkRestricted = false
            for observer in conditionObservers { NotificationCenter.default.removeObserver(observer) }
            conditionObservers = []
        }
    }

    private static var conditionObservers: [NSObjectProtocol] = []

    private static func setNetworkRestricted(_ restricted: Bool) {
        networkRestricted = restricted
        conditionsChanged()
    }

    /// A condition of `allowed` changed: if preloading is off now, nothing loaded ahead of time
    /// stays (a hidden page would go on spending a metered network's data until its time is up).
    private static func conditionsChanged() {
        ChromiumPreload.applyMode()   // keep the profile in sync as power, temperature or the network changes
        if !allowed { Preloader.disallowed() }
        LinkNet.pushConfig()   // the pages' link net predicts only while preloading is on; it logs either way
    }

    #if DEBUG
    /// Self-tests: the network monitor reports a constrained / expensive path (or not).
    static func setNetworkRestrictedForTesting(_ restricted: Bool) { setNetworkRestricted(restricted) }
    #endif

    // MARK: Lifecycle

    private static var started = false

    /// AppDelegate.startDeferredServices. Costs one defaults read in Efficiency mode.
    static func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(forName: .performanceModeDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { modeChanged() }
        }
        SearchPredictor.start()
        PointerPredictor.start()
        // The nets that feed each other and the Preloader (docs/predict-nets/).
        LinkNet.onPredict = { url, probability, webView in
            guard let tab = Features.tab(for: webView) else { return }
            Preloader.shared.predictedLink(url, probability: probability, in: webView, of: tab)
        }
        LinkNet.onUnpredict = { webView in Preloader.instance?.predictionEnded(in: webView) }
        SearchPredictor.sitePrior = { host in NextSiteNet.shared.prior(forHost: host) }
        LinkNet.start()
        // Switched to Performance: the open tabs' pages get the link scripts now (the link net's
        // also in Balanced, where it only logs what is clicked).
        var preloaded = mode.preloads, learning = mode.learns
        onModeChange { mode in
            if mode.preloads, !preloaded { LinkPreload.installInOpenTabs() }
            if mode.learns, !learning { LinkNet.installInOpenTabs() }
            // Sites' speculation-rules prefetches yield to Kite's own link loading (WebFeatureFlags).
            if mode.preloads != preloaded { WebFeatureFlags.preloadModeChanged() }
            preloaded = mode.preloads
            learning = mode.learns
        }
        modeChanged()
    }

    /// Parts that need to start or stop with the mode register here (in their own file,
    /// from a `static let` touched by their first use, or from `Predict.start` hooks below).
    private static var modeObservers: [@MainActor (PerformanceMode) -> Void] = []

    /// `observer` runs now and at every mode change.
    static func onModeChange(_ observer: @escaping @MainActor (PerformanceMode) -> Void) {
        modeObservers.append(observer)
        observer(mode)
    }

    private static func modeChanged() {
        updatePathMonitor()
        let mode = mode
        for observer in modeObservers { observer(mode) }
    }

    // MARK: Outcomes

    /// What preloading did, for Settings ▸ Performance and the self-tests. Counted in
    /// UserDefaults (a handful of integer writes a day).
    enum Counter: String, CaseIterable {
        /// A page was loaded ahead of time while typing / a sleeping tab was woken ahead of time.
        case pagesPreloaded, tabsPreloaded
        /// …and the user then opened exactly that page / selected that tab.
        case pagesUsed, tabsUsed

        var key: String { "predict." + rawValue }
    }

    static func count(_ counter: Counter) {
        UserDefaults.standard.set(UserDefaults.standard.integer(forKey: counter.key) + 1, forKey: counter.key)
    }

    /// Per-kind counters next to the totals, for analysing which source of preloads pays off
    /// (Settings shows only the totals): "predict.loaded.<kind>" and "predict.used.<kind>",
    /// kind = bar, newTab, hover, press, result, next, predicted, woken, barSearch (the bar's search
    /// results pages, counted as "bar" before Dec 18).
    static let kinds = SlotKind.allCases.map(\.name)

    static func count(kind: String, used: Bool) {
        let key = "predict." + (used ? "used." : "loaded.") + kind
        UserDefaults.standard.set(UserDefaults.standard.integer(forKey: key) + 1, forKey: key)
    }

    static var stats: [String: Int] {
        var out = mode.preloads ? PreloadMetrics.counts : [:]
        for counter in Counter.allCases { out[counter.rawValue] = UserDefaults.standard.integer(forKey: counter.key) }
        for kind in kinds {
            for prefix in ["loaded.", "used."] { out[prefix + kind] = UserDefaults.standard.integer(forKey: "predict." + prefix + kind) }
        }
        return out
    }

    /// Flushes any debounced or queued ML statistics, samples, and priors to disk
    /// synchronously before the process terminates (manual quit or Sparkle update).
    static func flush() {
        SearchPredictor.flushForQuit()
        PointerPredictor.flushForQuit()
        LinkLearning.flushForQuit()
        if NavJournal.enabled { NavJournal.shared.flush() }
        SlotAllocator.flushForQuit()
        PreloadMetrics.flush()
    }

    // MARK: Forgetting

    /// Parts that keep learned data register how to drop it from memory.
    private static var forgetters: [@MainActor () -> Void] = []
    static func onForget(_ forgetter: @escaping @MainActor () -> Void) { forgetters.append(forgetter) }

    /// Clear Browsing Data ▸ History, and "Reset what Kite learned" in Settings: every
    /// file in `directory`, the in-memory state of every part, and the counters.
    static func forget() {
        for forgetter in forgetters { forgetter() }
        PreloadMetrics.forget()
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files { try? FileManager.default.removeItem(at: file) }
        ImproveKite.samplesForgotten()
        for counter in Counter.allCases { UserDefaults.standard.removeObject(forKey: counter.key) }
        for kind in kinds { for prefix in ["loaded.", "used."] { UserDefaults.standard.removeObject(forKey: "predict." + prefix + kind) } }
    }
}

#if DEBUG
/// The feature's self-tests, one per part (each `-Kite…SelfTest YES`, background runs only).
@MainActor
enum PredictSelfTests {
    static func runIfRequested(_ app: AppDelegate) {
        let flags = ["KiteMLCoreSelfTest", "KitePreloadSelfTest", "KiteSearchPredictSelfTest", "KitePointerPredictSelfTest",
                     "KiteLinkNetSelfTest", "KiteNextSiteSelfTest", "KiteSlotAllocatorSelfTest", "KiteSearchNetSelfTest",
                     "KiteModifierClickSelfTest"]
        if flags.contains(where: { UserDefaults.standard.bool(forKey: $0) }) { Predict.ignoresNetwork = true }
        MLCoreSelfTest.runIfRequested(app)
        PreloadSelfTest.runIfRequested(app)
        SearchPredictSelfTest.runIfRequested(app)
        SearchNetSelfTest.runIfRequested(app)
        PointerPredictSelfTest.runIfRequested(app)
        LinkNetSelfTest.runIfRequested(app)
        NextSiteSelfTest.runIfRequested(app)
        SlotAllocatorSelfTest.runIfRequested(app)
        ModifierClickSelfTest.runIfRequested(app)
    }
}
#endif
