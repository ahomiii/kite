import Network
import UIKit

/// Predictive preloading on iPhone and iPad (docs/predictive-preload.md, docs/ios-preload.md):
/// the switchboard, with the API of the Mac's `Predict` (Sources/Kite/Predict/Predict.swift),
/// so the predictors shared with the Mac (SearchPredictor, NewTabPredictor) compile unchanged.
/// Everything that predicts or preloads asks `allowed` first, keeps its files in `directory`
/// and counts its outcomes in `stats`.
@MainActor
enum Predict {
    static var mode: PerformanceMode { Preferences.shared.performanceMode }

    /// Application Support/Predict: the same file names and formats as the Mac's folder.
    /// Created on first use (Performance only); survives Efficiency; emptied by `forget()`.
    static var directory: URL {
        #if DEBUG
        if let directoryForTesting { return directoryForTesting }
        #endif
        return defaultDirectory
    }

    static let defaultDirectory: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var url = support.appendingPathComponent("Predict", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        // Out of backups: the hashes are keyed by the `salt` next to them, so a backup would
        // allow guessing the addresses and searches offline.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }()

    #if DEBUG
    /// Tests: a temporary folder instead of the app's (set before anything predicts).
    static var directoryForTesting: URL?
    #endif

    // MARK: The gate

    /// May anything be predicted or preloaded right now? False in Efficiency, in Low Power
    /// Mode, at thermal state serious or worse, for 60 s after a memory warning, on a
    /// constrained network (Low Data Mode), while the app is in the background and in
    /// benchmark runs (unless KITE_BENCH_PREDICT=1). Callers add their own rules (private
    /// tabs, URL safety, an expensive network: Preloader).
    static var allowed: Bool {
        guard mode.preloads, !benchDisabled else { return false }
        if pathMonitor == nil { updateWatchers() }
        if lowPower { return false }
        if thermalState == .serious || thermalState == .critical { return false }
        if Date().timeIntervalSince(lastMemoryPressure) < memoryPressureCooldown { return false }
        if inBackground { return false }
        if network.constrained { return false }
        return true
    }

    /// Local feedback is independent of permission to spend network data.
    static var collects: Bool { mode.preloads && !benchDisabled }
    static var mayTrain: Bool { collects && !lowPower && !inBackground && thermalState != .serious && thermalState != .critical }
    private static var deferredTraining: [String: @MainActor () -> Void] = [:]
    static func afterLowPower(_ key: String, _ retry: @escaping @MainActor () -> Void) {
        if collects { deferredTraining[key] = retry }
    }

    /// The nets may be consulted (Performance only), on top of `allowed`.
    static var modelsAllowed: Bool { allowed && mode.usesModels }

    /// Cellular or a personal hotspot (not Low Data Mode, which stops everything): only the top
    /// typing guess and a pressed link may load hidden (Preloader); nothing else spends data.
    static var networkExpensive: Bool { network.expensive }

    static let memoryPressureCooldown: TimeInterval = 60
    private static var lastMemoryPressure = Date.distantPast

    /// TabLifecycle's memory warning (through `Preloader.memoryPressure`).
    static func noteMemoryPressure() { lastMemoryPressure = Date() }

    private static let benchDisabled = Bench.enabled && ProcessInfo.processInfo.environment["KITE_BENCH_PREDICT"] != "1"

    private static var lowPower: Bool {
        #if DEBUG
        if let value = conditionsForTesting.lowPower { return value }
        #endif
        return ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    private static var thermalState: ProcessInfo.ThermalState {
        #if DEBUG
        if let value = conditionsForTesting.thermal { return value }
        #endif
        return ProcessInfo.processInfo.thermalState
    }

    private static var inBackground: Bool {
        #if DEBUG
        if let value = conditionsForTesting.background { return value }
        #endif
        return UIApplication.shared.applicationState == .background
    }

    private static var network: (constrained: Bool, expensive: Bool) {
        #if DEBUG
        if let value = conditionsForTesting.network { return value }
        #endif
        return (networkConstrained, networkIsExpensive)
    }

    // Watched only in Performance: the network path, Low Power Mode, heat, the app's state.
    private static var pathMonitor: NWPathMonitor?
    private static var networkConstrained = false
    private static var networkIsExpensive = false
    private static var observers: [NSObjectProtocol] = []

    private static func updateWatchers() {
        if mode.preloads, !benchDisabled {
            guard pathMonitor == nil else { return }
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                let constrained = path.isConstrained, expensive = path.isExpensive
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        networkConstrained = constrained
                        networkIsExpensive = expensive
                        conditionsChanged()
                    }
                }
            }
            monitor.start(queue: .global(qos: .utility))
            pathMonitor = monitor
            let names: [Notification.Name] = [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange,
                                              UIApplication.didEnterBackgroundNotification, UIApplication.didBecomeActiveNotification]
            observers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { conditionsChanged() }
                }
            }
        } else {
            pathMonitor?.cancel()
            pathMonitor = nil
            networkConstrained = false
            networkIsExpensive = false
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
            deferredTraining.removeAll()
        }
    }

    /// A condition of `allowed` changed: if preloading is off now, nothing loaded ahead of time
    /// stays (a hidden page would go on spending data or memory until its time is up). On an
    /// expensive network only what it allows stays.
    private static func conditionsChanged() {
        if mayTrain, !deferredTraining.isEmpty {
            let waiting = deferredTraining
            deferredTraining.removeAll()
            for retry in waiting.values { retry() }
        }
        if !allowed { Preloader.disallowed() } else if networkExpensive { Preloader.instance?.networkBecameExpensive() }
    }

    #if DEBUG
    /// Tests: conditions as the system would report them (nil: the real one).
    struct Conditions {
        var lowPower: Bool?
        var thermal: ProcessInfo.ThermalState?
        var background: Bool?
        var network: (constrained: Bool, expensive: Bool)?
    }

    static var conditionsForTesting = Conditions() {
        didSet { conditionsChanged() }
    }

    static func resetMemoryPressureForTesting() { lastMemoryPressure = .distantPast }
    #endif

    // MARK: Lifecycle

    private static var started = false

    /// PredictFeature.install, at launch. In Efficiency it registers a few closures and an
    /// observer: no file, timer, monitor or script.
    static func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(forName: .performanceModeDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { modeChanged() }
        }
        SearchPredictor.start()
        modeChanged()
    }

    private static var modeObservers: [@MainActor (PerformanceMode) -> Void] = []

    /// `observer` runs now and at every mode change.
    static func onModeChange(_ observer: @escaping @MainActor (PerformanceMode) -> Void) {
        modeObservers.append(observer)
        observer(mode)
    }

    private static func modeChanged() {
        updateWatchers()
        let mode = mode
        for observer in modeObservers { observer(mode) }
    }

    // MARK: Outcomes

    /// What preloading did (Settings ▸ Performance, tests), in UserDefaults like the Mac.
    enum Counter: String, CaseIterable {
        case pagesPreloaded, tabsPreloaded
        case pagesUsed, tabsUsed

        var key: String { "predict." + rawValue }
    }

    static func count(_ counter: Counter) {
        UserDefaults.standard.set(UserDefaults.standard.integer(forKey: counter.key) + 1, forKey: counter.key)
    }

    /// The Mac's kinds, plus "visible" (a link on screen once scrolling stopped: iOS only).
    /// iOS never counts "predicted" or "woken" (no pointer nets, no sleeping-tab wakes).
    static let kinds = ["bar", "newTab", "hover", "press", "result", "next", "predicted", "woken", "visible"]

    static func count(kind: String, used: Bool) {
        let key = "predict." + (used ? "used." : "loaded.") + kind
        UserDefaults.standard.set(UserDefaults.standard.integer(forKey: key) + 1, forKey: key)
    }

    static var stats: [String: Int] {
        var out: [String: Int] = [:]
        for counter in Counter.allCases { out[counter.rawValue] = UserDefaults.standard.integer(forKey: counter.key) }
        for kind in kinds {
            for prefix in ["loaded.", "used."] { out[prefix + kind] = UserDefaults.standard.integer(forKey: "predict." + prefix + kind) }
        }
        return out
    }

    /// The app goes to the background: debounced statistics and queued samples reach the disk
    /// (iOS may end the app there without another word).
    static func flush() {
        SearchPredictor.flushForQuit()
    }

    // MARK: Forgetting

    private static var forgetters: [@MainActor () -> Void] = []
    static func onForget(_ forgetter: @escaping @MainActor () -> Void) { forgetters.append(forgetter) }

    /// Clear History and Website Data, and Settings ▸ Performance: every file in `directory`,
    /// what each part holds in memory, and the counters.
    static func forget() {
        for forgetter in forgetters { forgetter() }
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files { try? FileManager.default.removeItem(at: file) }
        for counter in Counter.allCases { UserDefaults.standard.removeObject(forKey: counter.key) }
        for kind in kinds { for prefix in ["loaded.", "used."] { UserDefaults.standard.removeObject(forKey: "predict." + prefix + kind) } }
    }
}
