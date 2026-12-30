import AppKit
#if canImport(Sparkle)
import Sparkle
#endif

/// The single seam between Kite and Sparkle: nothing else imports Sparkle.
///
/// Mirrors Clamshell's updater policy:
/// - Automatic check + download + install ON by default (`SUEnableAutomaticChecks`
///   and `SUAutomaticallyUpdate` in Info.plist, so Sparkle skips its first-run
///   consent prompt).
/// - One automatic-updates switch and an opt-in beta channel switch in Settings ▸ About,
///   plus manual Check Now in Settings ▸ About and Kite ▸ Check for Updates….
/// - Updates download in the background and install on quit/relaunch; right before
///   relaunching, session state and ML training stats/samples/priors are flushed to disk.
@MainActor
final class UpdaterController {
    static let shared = UpdaterController()

    private nonisolated static let automaticKey = "SUEnableAutomaticChecks"
    nonisolated static let betaUpdatesKey = "betaUpdates"
    nonisolated static let betaBuildsFoundKey = "betaBuildsFound"
    private nonisolated static let lastBackgroundCheckKey = "lastBackgroundUpdateCheck"
    nonisolated static let localFeedKey = "KiteUpdateFeed"

    #if canImport(Sparkle)
    private lazy var channels = UpdateChannelDelegate(defaults: defaults)
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: channels, userDriverDelegate: nil)
    #endif
    private let defaults: UserDefaults
    private var started = false
    private var activeObserver: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Starts Sparkle's scheduled background checks. Called once from
    /// `AppDelegate.startDeferredServices` in normal interactive launches only
    /// (never in background self-tests, headless agent runs, or benchmarks).
    /// Only the default profile's process checks on its own: every profile is its own Kite
    /// process (`-KiteProfile`), and several updaters would download and install the same
    /// update at once (Check Now from a profile window still works, via `checkForUpdates`).
    func start() {
        guard ProfileContext.id == nil else { return }
        startUpdater()
    }

    private func startUpdater() {
        guard !started, !AppDelegate.isBackground, !Bench.enabled else { return }
        started = true
        #if canImport(Sparkle)
        let checkedBeforeStart = controller.updater.lastUpdateCheckDate
        controller.startUpdater()
        // A copy that opted out of beta while still running a beta build asks for
        // the stable return build promptly instead of waiting for the next cycle.
        if !defaults.bool(forKey: Self.betaUpdatesKey), channels.onBetaBuild {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, !self.controller.updater.sessionInProgress,
                      self.controller.updater.lastUpdateCheckDate == checkedBeforeStart else { return }
                self.controller.updater.checkForUpdatesInBackground()
            }
        }
        if activeObserver == nil {
            activeObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkInBackgroundIfDue() }
            }
        }
        #endif
    }

    var isAvailable: Bool {
        #if canImport(Sparkle)
        return true
        #else
        return false
        #endif
    }

    /// One switch drives both halves: off means Sparkle neither checks nor downloads.
    /// In background self-tests (where Sparkle is never started), backs directly onto
    /// `defaults` so settings round-trips stay isolated and deterministic.
    var automaticallyUpdates: Bool {
        get {
            #if canImport(Sparkle)
            if !AppDelegate.isBackground {
                return controller.updater.automaticallyChecksForUpdates
            }
            #endif
            return defaults.object(forKey: Self.automaticKey) == nil ? true : defaults.bool(forKey: Self.automaticKey)
        }
        set {
            #if canImport(Sparkle)
            if !AppDelegate.isBackground {
                controller.updater.automaticallyChecksForUpdates = newValue
                controller.updater.automaticallyDownloadsUpdates = newValue
                return
            }
            #endif
            defaults.set(newValue, forKey: Self.automaticKey)
            defaults.set(newValue, forKey: "SUAutomaticallyUpdate")
        }
    }

    /// Opt-in beta channel (Settings ▸ About, off by default). Turning it off while
    /// running the newest beta found checks immediately for the stable "return" build.
    var receivesBetaUpdates: Bool {
        get { defaults.bool(forKey: Self.betaUpdatesKey) }
        set {
            defaults.set(newValue, forKey: Self.betaUpdatesKey)
            #if canImport(Sparkle)
            guard started, !controller.updater.sessionInProgress,
                  newValue || channels.runsNewestBetaFound else { return }
            controller.updater.checkForUpdatesInBackground()
            #endif
        }
    }

    /// Manual check with Sparkle's standard UI (progress + release notes).
    func checkForUpdates() {
        #if canImport(Sparkle)
        guard !AppDelegate.isBackground else { return }
        if !started { startUpdater() }
        controller.checkForUpdates(nil)
        #endif
    }

    /// Hourly throttled silent background check so a mostly-asleep Mac still gets fixes.
    /// Uses its own timestamp key so manual checks don't suppress background checks.
    func checkInBackgroundIfDue() {
        #if canImport(Sparkle)
        guard started, !AppDelegate.isBackground,
              controller.updater.automaticallyChecksForUpdates,
              !controller.updater.sessionInProgress else { return }
        let last = defaults.object(forKey: Self.lastBackgroundCheckKey) as? Date ?? .distantPast
        let elapsed = Date().timeIntervalSince(last)
        guard elapsed > 3600 || elapsed < 0 else { return }
        defaults.set(Date(), forKey: Self.lastBackgroundCheckKey)
        controller.updater.checkForUpdatesInBackground()
        #endif
    }

    /// Accepts a local test feed URL (127.0.0.1 / localhost / ::1) for local end-to-end
    /// update testing without ever letting defaults redirect updates to another server.
    static func localFeed(_ value: String?) -> String? {
        guard let value, let url = URL(string: value),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(percentEncoded: false)?.lowercased(),
              ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host),
              url.user == nil, url.password == nil
        else { return nil }
        return url.absoluteString
    }
}

/// Which Sparkle channels a copy accepts (copied from Clamshell). Items without a
/// channel are stable releases and are always offered.
enum UpdateChannel {
    /// A build for copies that opted into beta updates.
    static let beta = "beta"
    /// Stable code under a build number above the beta, for copies leaving beta.
    static let stableReturn = "return"

    static func allowed(betaUpdates: Bool, onBetaBuild: Bool) -> Set<String> {
        if betaUpdates { return [beta] }
        return onBetaBuild ? [stableReturn] : []
    }

    static func onBetaBuild(defaults: UserDefaults, currentBuild: String?) -> Bool {
        guard let currentBuild, !currentBuild.isEmpty else { return false }
        return found(in: defaults).contains(currentBuild)
    }

    static func runsNewestBetaFound(defaults: UserDefaults, currentBuild: String?) -> Bool {
        guard let currentBuild, !currentBuild.isEmpty else { return false }
        return found(in: defaults).last == currentBuild
    }

    static func found(in defaults: UserDefaults) -> [String] {
        defaults.stringArray(forKey: UpdaterController.betaBuildsFoundKey) ?? []
    }

    static func noteFound(build: String, in defaults: UserDefaults) {
        var builds = found(in: defaults).filter { $0 != build }
        builds.append(build)
        defaults.set(Array(builds.suffix(maxFound)), forKey: UpdaterController.betaBuildsFoundKey)
    }

    static let maxFound = 20
}

#if canImport(Sparkle)
@MainActor
private final class UpdateChannelDelegate: NSObject, SPUUpdaterDelegate {
    private let defaults: UserDefaults
    private let currentBuild: String?

    init(defaults: UserDefaults,
         currentBuild: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) {
        self.defaults = defaults
        self.currentBuild = currentBuild
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        UpdateChannel.allowed(
            betaUpdates: defaults.bool(forKey: UpdaterController.betaUpdatesKey),
            onBetaBuild: onBetaBuild)
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        #if DEBUG
        return UpdaterController.localFeed(LaunchArguments.string(UpdaterController.localFeedKey))
        #else
        return nil
        #endif
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        guard item.channel == UpdateChannel.beta else { return }
        UpdateChannel.noteFound(build: item.versionString, in: defaults)
    }

    /// The Chromium engine's clone in Contents/Frameworks (EngineBundle) isn't part of the signed app:
    /// Sparkle's delta updates check the bundle against the old version first and would fall back to the
    /// full download, so it is taken out before any install (also an install on quit). The next Chromium
    /// launch clones it back from the engine store.
    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        EngineBundle.removeFromBundle()
    }

    /// Belt-and-braces flush right before Sparkle terminates and relaunches Kite:
    /// guarantees session tabs and all ML training stats/samples/priors are safely on disk.
    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        SessionStore.shared.saveNow(sync: true)
        BookmarkStore.shared.flushSync()
        ReadingList.shared.flushSync()
        Predict.flush()
        LoginSync.shared.flushToDisk()
        EngineBundle.removeFromBundle()
    }

    var onBetaBuild: Bool { UpdateChannel.onBetaBuild(defaults: defaults, currentBuild: currentBuild) }
    var runsNewestBetaFound: Bool {
        UpdateChannel.runsNewestBetaFound(defaults: defaults, currentBuild: currentBuild)
    }
}
#endif
