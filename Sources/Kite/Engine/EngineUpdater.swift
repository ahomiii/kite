import Foundation
import Network

/// Keeps an installed engine up to date with Ardia's newest stable release (docs/chromium-engine.md).
///
/// While an engine is installed: a check about 30 s after launch (when the last one was over an hour
/// ago) and then every 6 hours, at utility priority. A newer stable release is downloaded, verified,
/// probed and made active in the background (EngineInstaller); the running Kite keeps the engine it
/// loaded, the next launch uses the new one, and the previous one stays until the new one has started
/// once (`EngineStore.confirmLaunched`), so a bad engine can be rolled back.
///
/// Never in Low Power Mode or on a constrained or expensive network (Low Data Mode, a hotspot, cellular),
/// the same rule as Kite's preloading (Predict.allowed); the download itself also refuses such networks.
/// Failed checks back off: 30 min, 1 h, 2 h … up to a day.
@MainActor
final class EngineUpdater {
    static let shared = EngineUpdater()

    static let interval: TimeInterval = 6 * 60 * 60
    static let launchDelay: TimeInterval = 30
    private static let lastCheckKey = "engineLastUpdateCheck"
    private static let failuresKey = "engineUpdateFailures"

    private var timer: Timer?
    private var monitor: NWPathMonitor?
    private var networkRestricted = false
    private var started = false
    /// Set by the last check: shown on the settings page.
    private(set) var lastResult: String?
    private(set) var newestKnown: String?

    /// From AppDelegate.startDeferredServices. Only the default profile's process updates (the engine is
    /// shared by all profiles), never in background test runs (unless `-KiteEngineUpdaterTest YES`),
    /// headless agent runs or benchmarks.
    func start() {
        EngineBundle.cleanUpIfUninstalled()
        guard !started, ProfileContext.id == nil, !Bench.enabled, !AgentHeadless.isHidden else { return }
        #if DEBUG
        if AppDelegate.isTestBackground, !LaunchArguments.bool("KiteEngineUpdaterTest") { return }
        #else
        if AppDelegate.isTestBackground { return }
        #endif
        started = true
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let restricted = path.isConstrained || path.isExpensive
            DispatchQueue.main.async { MainActor.assumeIsolated { EngineUpdater.shared.networkRestricted = restricted } }
        }
        monitor.start(queue: .global(qos: .utility))
        self.monitor = monitor
        let since = Date().timeIntervalSince(UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast)
        schedule(after: since > 3600 ? Self.launchDelay : max(Self.launchDelay, min(Self.interval - since, Self.interval)))
    }

    private func schedule(after seconds: TimeInterval) {
        timer?.invalidate()
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { _ = Task { await EngineUpdater.shared.checkInBackground() } }
        }
        timer.tolerance = min(seconds * 0.1, 600)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// May the background updater download now?
    var conditionsAllow: Bool {
        !ProcessInfo.processInfo.isLowPowerModeEnabled && !networkRestricted
    }

    private func checkInBackground() async {
        defer { if started { schedule(after: nextDelay) } }
        guard EngineStore.isInstalled, !EngineInstaller.shared.isBusy else { return }
        guard conditionsAllow else { lastResult = "Waiting for a network that isn’t metered"; return }
        _ = await check(manual: false)
    }

    private var nextDelay: TimeInterval {
        let failures = UserDefaults.standard.integer(forKey: Self.failuresKey)
        guard failures > 0 else { return Self.interval }
        return min(30 * 60 * pow(2, Double(failures - 1)), 24 * 60 * 60)
    }

    enum Outcome: Equatable { case upToDate(String), installed(String), failed(String), busy }

    /// Looks for a newer stable release and installs it. `manual`: the user's "Check for updates" (also on
    /// a metered network: the user asked).
    func check(manual: Bool) async -> Outcome {
        guard EngineStore.isInstalled else { return .failed("The Chromium engine isn’t installed.") }
        let installer = EngineInstaller.shared
        guard !installer.isBusy else { return .busy }
        UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
        let release: EngineRelease
        do { release = try await EngineRelease.latest() } catch {
            return failed(error)
        }
        newestKnown = release.version
        guard let current = EngineStore.active?.version, Self.isNewer(release.version, than: current) else {
            UserDefaults.standard.removeObject(forKey: Self.failuresKey)
            lastResult = "Up to date"
            return .upToDate(EngineStore.active?.version ?? release.version)
        }
        if EngineStore.installedVersions.contains(release.version) {
            // Downloaded before and kept (a rollback went back from it): don't fetch the same engine again.
            lastResult = "Up to date"
            return .upToDate(current)
        }
        let ok = await installer.install(release, background: !manual, allowExpensiveNetwork: manual)
        if ok {
            UserDefaults.standard.removeObject(forKey: Self.failuresKey)
            lastResult = "Updated to \(release.version); used from the next launch"
            return .installed(release.version)
        }
        if installer.state.phase == .cancelled { return .failed("Cancelled.") }
        return failed(installer.state.error ?? "The update failed.")
    }

    private func failed(_ error: Any) -> Outcome {
        let text = (error as? LocalizedError)?.errorDescription ?? (error as? String) ?? String(describing: error)
        let defaults = UserDefaults.standard
        defaults.set(min(defaults.integer(forKey: Self.failuresKey) + 1, 10), forKey: Self.failuresKey)
        lastResult = text
        return .failed(text)
    }

    /// "0.2.53" > "0.2.52", "0.10.0" > "0.9.9" (numeric, piece by piece).
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        candidate.compare(current, options: .numeric) == .orderedDescending
    }
}
