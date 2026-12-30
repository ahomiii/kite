import AppKit
import WebKit

/// Keeps memory low without surprising the user: a background tab sleeps (its web
/// content process exits; it reloads when selected) only after it went unused for
/// the user's setting (Settings ▸ Performance, default 3 hours, or never), however
/// much memory it uses and however many tabs are open, and never while it holds
/// something a reload would lose (`protection`). Only critical memory pressure
/// (macOS is about to start killing apps) sleeps tabs sooner: one at a time, the
/// least recently used first, every `criticalStepSeconds` while pressure stays
/// critical (`criticalRelief`), only ones unused for `criticalPressureIdleSeconds`,
/// never with "Never".
/// A memory-pressure warning makes hidden tabs give memory back without reloading
/// (`releaseHiddenTabMemory`); in Efficiency mode so does a minute hidden, and tabs sleep after an hour unless the
/// user picked a time (`Preferences.sleepTabsAfterMinutes`). One timer with a large tolerance, so the CPU can stay
/// asleep; in Efficiency a second one while a tab hidden less than a minute waits (`tabLeftScreen`).
@MainActor
final class TabLifecycle {
    static let shared = TabLifecycle()
    var modelsProvider: (() -> [BrowserModel])?
    private var timer: Timer?
    private var pressure: DispatchSourceMemoryPressure?

    func start() {
        let timer = Timer(timeInterval: 120, repeats: true) { _ in
            MainActor.assumeIsolated { TabLifecycle.shared.tick() }
        }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated {
                TabLifecycle.shared.handleMemoryPressure(critical: source.data.contains(.critical))
            }
        }
        source.resume()
        pressure = source

        // Nobody looks at any page while the displays sleep: every tab gives memory back, the one on screen too.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { TabLifecycle.shared.displaysSlept() }
        }
    }

    /// Efficiency mode only (the owner's decision, Dec 20): in Balanced and Performance, tabs keep everything.
    func displaysSlept() {
        guard Self.hiddenReleaseAfterIdle else { return }
        releaseHiddenTabMemory(hiddenFor: 0, includingShown: true)
    }

    // MARK: A minute after a tab leaves the screen (Efficiency mode)

    private var hiddenTimer: Timer?

    /// A tab left the screen. In Efficiency mode its memory goes back a minute later (the lifecycle timer alone
    /// would take up to four). One timer, only while such a tab waits.
    func tabLeftScreen() { waitForHiddenTabs(after: Self.hiddenReleaseSeconds) }

    private func waitForHiddenTabs(after seconds: TimeInterval) {
        guard Self.hiddenReleaseAfterIdle, hiddenTimer == nil else { return }
        let timer = Timer(timeInterval: seconds + 1, repeats: false) { _ in
            MainActor.assumeIsolated { TabLifecycle.shared.hiddenTimerFired() }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        hiddenTimer = timer
    }

    private func hiddenTimerFired() {
        hiddenTimer = nil
        guard Self.hiddenReleaseAfterIdle else { return }
        trimBackForwardCaches()
        releaseHiddenTabMemory()
        // Tabs left since the timer started.
        var idle: [TimeInterval] = []
        for model in modelsProvider?() ?? [] {
            idle += model.allTabs.filter { $0.isLive && !$0.memoryReleased && $0 !== model.selectedTab }.map(\.idleSeconds)
        }
        if let longest = idle.filter({ $0 < Self.hiddenReleaseSeconds }).max() { waitForHiddenTabs(after: Self.hiddenReleaseSeconds - longest) }
    }

    #if DEBUG
    var hiddenTimerIsWaiting: Bool { hiddenTimer != nil }
    func fireHiddenTimerForTesting() { hiddenTimer?.fire() }
    #endif

    /// What the timer does every two minutes or so.
    func tick() {
        sweep(olderThan: nil)
        trimBackForwardCaches()
        compactIdleTabs()
        if Self.hiddenReleaseAfterIdle { releaseHiddenTabMemory() } else if let keep = Self.keptWhole { releaseHiddenTabMemory(keeping: keep) }
    }

    /// What a memory-pressure event does (also triggered by the benchmark, SIGUSR2).
    /// A warning only drops caches; tabs sleep only under critical pressure, and then
    /// after everything that costs no reload was given back.
    func handleMemoryPressure(critical: Bool) {
        HealthMonitor.shared.recordMemoryPressure(critical: critical)
        trimBackForwardCaches(all: true)
        releaseHiddenTabMemory(hiddenFor: 0)
        WebEngine.shared.dropSpareWebView()
        Preloader.memoryPressure()   // drops hidden pages and woken tabs, pauses predicting a minute
        ChromiumPreload.memoryPressure()   // the engine's own preloading follows the same pause
        Tab.dropSwitchFrames()
        Tab.dropAllParked()   // pages kept for an instant Back after a preloaded page was opened
        URLCache.shared.removeAllCachedResponses()
        FaviconStore.shared.trimMemory()
        if critical { beginCriticalRelief() }
    }

    /// Under critical memory pressure, background tabs unused this long may sleep
    /// (a tab left a few minutes ago is likely to be wanted back).
    static let criticalPressureIdleSeconds: TimeInterval = 5 * 60

    // MARK: Critical pressure, one tab at a time

    /// While pressure stays critical, one more tab sleeps this often (Chrome: 5 s, Firefox: 10 s).
    static let criticalStepSeconds: TimeInterval = 5
    private var criticalTimer: Timer?
    /// Tabs slept in the current critical episode, and the most it may sleep: half of the live
    /// background tabs when it began (the pressure may come from another app Kite cannot relieve).
    private(set) var criticalEpisodeDiscards = 0
    private(set) var criticalEpisodeCap = 0
    var criticalReliefActive: Bool { criticalTimer != nil }

    /// Critical pressure (a `DispatchSourceMemoryPressure` event, which fires once per level
    /// change): one tab sleeps now, then one per `criticalStepSeconds` while the kernel's level
    /// stays critical. Before, every background tab idle 5 min slept at once, and nothing more
    /// happened if pressure stayed. The timer exists only during an episode.
    func beginCriticalRelief() {
        guard Preferences.shared.sleepTabsAfterMinutes > 0 else { return }   // "Never": not under pressure either
        if criticalTimer == nil {
            criticalEpisodeDiscards = 0
            let background = (modelsProvider?() ?? []).reduce(0) { sum, model in
                sum + model.allTabs.filter { $0.isLive && !isShown($0, in: model) }.count
            }
            criticalEpisodeCap = max(1, background / 2)
        }
        guard criticalEpisodeDiscards < criticalEpisodeCap, discardOneUnderPressure() else {
            endCriticalRelief()
            return
        }
        guard criticalTimer == nil else { return }
        let timer = Timer(timeInterval: Self.criticalStepSeconds, repeats: true) { _ in
            MainActor.assumeIsolated { TabLifecycle.shared.criticalReliefTick() }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        criticalTimer = timer
    }

    /// One step of an episode: stops once pressure is no longer critical, the cap is reached
    /// or no tab may sleep.
    func criticalReliefTick() {
        guard Self.systemPressureLevel() >= Self.criticalLevel, criticalEpisodeDiscards < criticalEpisodeCap,
              discardOneUnderPressure() else {
            endCriticalRelief()
            return
        }
    }

    private func endCriticalRelief() {
        criticalTimer?.invalidate()
        criticalTimer = nil
    }

    /// Sleeps the best candidate (`criticalCandidates`); false when there is none.
    @discardableResult
    private func discardOneUnderPressure() -> Bool {
        for tab in criticalCandidates() {
            guard let model = tab.owner else { continue }
            discard(tab, in: model)
            if tab.isLive { continue }   // Chromium found the page busy: the next one
            criticalEpisodeDiscards += 1
            return true
        }
        return false
    }

    /// Who sleeps first under critical pressure: never the selected tab, a tab used in the last
    /// `criticalPressureIdleSeconds`, or one with a hard protection; soft-protected tabs only after
    /// every other one. Then the least recently used (by the minute), and among tabs left in the
    /// same minute the one using the most memory (Chrome's and Firefox's order).
    func criticalCandidates() -> [Tab] {
        var candidates: [(tab: Tab, rank: Int, idleMinutes: Int, footprint: UInt64)] = []
        for model in modelsProvider?() ?? [] {
            for tab in model.allTabs where !isShown(tab, in: model) && tab.isLive && !Preloader.isWoken(tab)
                && tab.idleSeconds > Self.criticalPressureIdleSeconds {
                let level = protection(of: tab)
                guard level != .hard, let webView = tab.webView else { continue }
                candidates.append((tab, level.rawValue, Int(tab.idleSeconds / 60), Self.footprint(of: webView) ?? 0))
            }
        }
        candidates.sort { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            if a.idleMinutes != b.idleMinutes { return a.idleMinutes > b.idleMinutes }
            return a.footprint > b.footprint
        }
        return candidates.map(\.tab)
    }

    /// The kernel's memory pressure level (`kern.memorystatus_vm_pressure_level`, what WebKit and
    /// Firefox read): 1 normal, 2 warning, 4 critical. Read only during a critical episode.
    static let criticalLevel: Int32 = 4
    static func systemPressureLevel() -> Int32 {
        #if DEBUG
        if let level = pressureLevelOverride { return level }
        #endif
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return 0 }
        return level
    }

    // MARK: Protections

    /// What keeps a background tab from sleeping. `hard`: never (it is on screen, plays or
    /// records, shows picture in picture, an agent drives it, its Web Inspector is open).
    /// `soft`: not on the proactive clock, only under critical pressure, after every
    /// unprotected tab (the user typed into it, it shows a PDF, it played sound in the last
    /// minute, it is still loading; with `-KiteKeepFrequentTabs`, pinned tabs and favorites and
    /// tabs visited often).
    enum Protection: Int, Comparable {
        case none, soft, hard
        static func < (a: Protection, b: Protection) -> Bool { a.rawValue < b.rawValue }
    }

    /// A tab heard this recently counts as playing (paused between two tracks or videos).
    static let audioGraceSeconds: TimeInterval = 60
    /// A main-frame load counts as "loading" this long; a page that never finishes is not protected forever.
    static let loadingGraceSeconds: TimeInterval = 120
    /// `-KiteKeepFrequentTabs YES`: pinned tabs, favorites and tabs visited `frequentVisits` times
    /// lately (decaying by half a day) skip the proactive sleep. Off by default: it keeps more
    /// pages loaded (Tier-1 compacted) than today, a memory cost no benchmark can show as neutral.
    static var keepsFrequentTabs = LaunchArguments.bool("KiteKeepFrequentTabs")   // var: self-tests
    static let frequentVisits: Double = 10

    func protection(of tab: Tab) -> Protection {
        if isPinnedAlive(tab) || tab.isAudible || tab.isInPictureInPicture { return .hard }
        if let webView = tab.webView {
            if WebKitPrivate.isPlayingAudio(webView) || webView.cameraCaptureState != .none
                || webView.microphoneCaptureState != .none { return .hard }
            if DevTools.isEnabled, DevTools.isInspectorOpen(webView) { return .hard }
        }
        let now = Tab.awakeNow()
        if tab.hadUserEdits || tab.showsPDF || tab.showsFormResult { return .soft }
        if let ended = tab.audibleEndedAt, now - ended < Self.audioGraceSeconds { return .soft }
        if tab.isLoading, now - tab.loadStartedAt < Self.loadingGraceSeconds { return .soft }
        if Self.keepsFrequentTabs, tab.kind != .normal || tab.visits >= Self.frequentVisits { return .soft }
        return .none
    }

    /// Tabs that must stay loaded although not selected: on screen (Arc split view,
    /// `keepAlive`) or used by an agent lately. (Each page by itself: while any agent was
    /// active, every page any agent had ever touched stayed loaded and running.)
    private func isPinnedAlive(_ tab: Tab) -> Bool { tab.keepAlive || AgentHooks.isInUse(tab) }

    // MARK: Agents' off-screen windows

    /// An agent's page in its own off-screen window sleeps after this long without a call on it
    /// (or after the user's setting, if shorter). Nobody sees these pages or finds them reloading;
    /// the agent's next call loads the page again before it runs (AgentTools.call).
    nonisolated static let agentIdleSeconds: TimeInterval = 30 * 60

    /// `model` is an agent's off-screen window (the app itself isn't headless).
    private func isAgentsOwn(_ model: BrowserModel) -> Bool { !AgentHeadless.isHidden && AgentHeadless.isAgentModel(model) }

    /// `tab` is what `model`'s window shows. The last page of an agent's off-screen window is
    /// selected too, but shown to nobody: it counts as a background tab once no agent uses it
    /// (it stayed loaded until Kite quit).
    private func isShown(_ tab: Tab, in model: BrowserModel) -> Bool {
        tab === model.selectedTab && (!isAgentsOwn(model) || isPinnedAlive(tab) || AgentHooks.isAsking(tab))
    }

    /// Puts `tab` to sleep. An agent's off-screen window also lets go of the web view it showed.
    private func discard(_ tab: Tab, in model: BrowserModel) {
        tab.discard(automatic: true)
        guard tab === model.selectedTab, !tab.isLive else { return }
        (NSApp.delegate as? AppDelegate)?.windows.first { $0.model === model }?.webContainer.show(nil)
    }

    /// Sleeps live background tabs unused for more than `seconds` (nil: the user's
    /// setting) that hold nothing a reload would lose (`protection`). "Never" (0) keeps
    /// every tab, also under memory pressure.
    func sweep(olderThan seconds: TimeInterval?) {
        let minutes = Preferences.shared.sleepTabsAfterMinutes
        guard minutes > 0 || seconds == 0 else { return }
        let setting = seconds ?? TimeInterval(minutes * 60)
        for model in modelsProvider?() ?? [] {
            let agents = isAgentsOwn(model)
            let limit = agents ? min(setting, Self.agentIdleSeconds) : setting
            // (A tab woken ahead of time has its own, shorter clock: Predict/Preloader.)
            for tab in model.allTabs where !isShown(tab, in: model) && tab.isLive && !Preloader.isWoken(tab) {
                guard tab.idleSeconds > limit, protection(of: tab) == .none, !agents || !AgentHooks.isAsking(tab) else { continue }
                discard(tab, in: model)
            }
        }
    }

    /// A background tab keeps its back/forward cache this long after it was last
    /// shown, the tab on screen this long after its last navigation.
    /// (In Efficiency mode a hidden tab's goes with its other memory, after a minute.)
    static var backForwardCacheBackgroundSeconds: TimeInterval {
        Preferences.shared.performanceMode.releasesHiddenTabMemory ? hiddenReleaseSeconds : 120
    }
    static let backForwardCacheSeconds: TimeInterval = 300

    /// Frees the back/forward caches nobody is likely to use any more. WebKit keeps the
    /// previous pages of each tab for an instant Back, and for a page of another site
    /// that is its whole web content process (a left YouTube tab: 300–900 MB), kept
    /// suspended until two newer ones push it out. Back still works afterwards: it
    /// reloads the page. `all`: every tab (memory pressure).
    func trimBackForwardCaches(all: Bool = false) {
        let now = Date()
        for model in modelsProvider?() ?? [] {
            let selected = model.selectedTab
            for tab in model.allTabs where tab.isLive && !tab.backForwardCacheCleared {
                guard let webView = tab.webView else { continue }
                // A navigation under way may be Back to one of those pages: next time, or under memory pressure.
                if !all, tab.isLoading, Tab.awakeNow() - tab.loadStartedAt < Self.loadingGraceSeconds { continue }
                let visible = tab === selected || tab.keepAlive
                let due = all
                    || (!visible && tab.idleSeconds > Self.backForwardCacheBackgroundSeconds)
                    || now.timeIntervalSince(tab.lastCommit) > Self.backForwardCacheSeconds
                guard due else { continue }
                WebKitPrivate.clearBackForwardCache(webView)
                tab.backForwardCacheCleared = true
            }
        }
    }

    /// Tier 1 compaction: background tabs idle this long drop caches/GC/JIT and stay
    /// suspended in-place (zero reload, zero lost state) until the pointer heads toward them
    /// or the user switches back.
    nonisolated static let compactIdleSeconds: TimeInterval = 20 * 60
    /// PIDs currently suspended via Tier 1 compaction (so we never double-suspend a shared PID).
    private var compactedPIDs: Set<pid_t> = []

    /// Marks any tabs sharing `pid` as awake after one of them resumed the WebContent process.
    func didResumeCompacted(pid: pid_t) {
        compactedPIDs.remove(pid)
        for model in modelsProvider?() ?? [] {
            for tab in model.allTabs where tab.isCompacted {
                if let webView = tab.webView, TaskManager.webProcessID(webView) == pid {
                    tab.isCompacted = false
                    tab.compactedAt = nil
                    tab.memoryReleased = false
                }
            }
        }
    }

    /// Tier 1 in-place compaction: background tabs unused for `seconds` (default 20 min)
    /// flush WebKit caches/GC/decoded images and remain suspended so their RAM stays small
    /// and macOS's VM compressor can pack the untouched remainder. Skips active fullscreen
    /// playback, audible/capturing/split/agent tabs, and any PID shared with an on-screen tab.
    func compactIdleTabs(olderThan seconds: TimeInterval = TabLifecycle.compactIdleSeconds) {
        guard !PageFullscreen.shared.isActive else { return }
        let now = Date()
        let models = modelsProvider?() ?? []
        // A process another tab shows, or one an agent or a woken tab uses, is never suspended.
        var onScreen = Set<pid_t>()
        for model in models {
            for tab in model.allTabs {
                guard let webView = tab.webView, webView.window != nil || tab === model.selectedTab || isPinnedAlive(tab) || Preloader.isWoken(tab),
                      let pid = TaskManager.webProcessID(webView) else { continue }
                onScreen.insert(pid)
            }
        }
        var suspended = Set<pid_t>()
        defer { markCompacted(sharing: suspended, in: models, at: now) }
        for model in models {
            for tab in model.allTabs where tab !== model.selectedTab && tab.isLive && !tab.isCompacted && !isPinnedAlive(tab) && !Preloader.isWoken(tab) {
                guard let webView = tab.webView, webView.window == nil, !tab.isAudible, !tab.isInPictureInPicture,
                      tab.idleSeconds >= seconds,
                      let pid = TaskManager.webProcessID(webView), !onScreen.contains(pid) else { continue }
                if WebKitPrivate.isPlayingAudio(webView) || webView.cameraCaptureState != .none
                    || webView.microphoneCaptureState != .none { continue }
                if !tab.backForwardCacheCleared {
                    WebKitPrivate.clearBackForwardCache(webView)
                    tab.backForwardCacheCleared = true
                }
                webView.setAllMediaPlaybackSuspended(true)
                if compactedPIDs.contains(pid) {
                    tab.isCompacted = true
                    tab.compactedAt = now
                    tab.memoryReleased = true
                } else if WebKitPrivate.suspendProcessForCompaction(webView) {
                    compactedPIDs.insert(pid)
                    suspended.insert(pid)
                    tab.isCompacted = true
                    tab.compactedAt = now
                    tab.memoryReleased = true
                    HealthMonitor.shared.recordCompaction()
                }
            }
        }
    }

    /// Compaction suspends a whole web content process: every tab it shows (a page and its popups) is
    /// compacted with it, so whichever of them comes on screen first resumes it (`Tab.resumeIfCompacted`).
    private func markCompacted(sharing pids: Set<pid_t>, in models: [BrowserModel], at now: Date) {
        guard !pids.isEmpty else { return }
        for model in models {
            for tab in model.allTabs where tab.isLive && !tab.isCompacted {
                guard let webView = tab.webView, let pid = TaskManager.webProcessID(webView), pids.contains(pid) else { continue }
                tab.isCompacted = true
                tab.compactedAt = now
                tab.memoryReleased = true
            }
        }
    }

    /// A background tab is this long off screen before its process gives memory back.
    nonisolated static let hiddenReleaseSeconds: TimeInterval = 60
    /// Also release tabs hidden for `hiddenReleaseSeconds` on the lifecycle timer, not
    /// only under memory pressure: in Efficiency mode only (the owner's rule since Dec 18), or
    /// with `-KiteHiddenRelease YES`. Measured on 6 real tabs it saved 12 % of Kite's memory
    /// but made switching back to such a tab slower (page on screen again: median 65 → 92 ms,
    /// a heavy page up to +170 ms), so Balanced and Performance keep hidden tabs whole.
    static var hiddenReleaseAfterIdle: Bool { forcedHiddenRelease || Preferences.shared.performanceMode.releasesHiddenTabMemory }
    private static let forcedHiddenRelease = LaunchArguments.bool("KiteHiddenRelease")

    /// Research switch only, off by default (the owner's decision, Dec 20: Performance keeps every tab whole; Efficiency
    /// already gives back the memory of every tab hidden for `hiddenReleaseSeconds`). `-KiteKeepWhole <n>`: the background
    /// tabs behind the n most recently shown give memory back on the timer (Chromium's ranking; 12 real tabs, owner's
    /// settings: about 250 MB, +26 ms when going back to one of them).
    static let keptWhole: Int? = LaunchArguments.string("KiteKeepWhole").flatMap(Int.init).flatMap { $0 < 0 ? nil : $0 }

    /// Under memory pressure (a warning, before macOS starts killing apps), hidden tabs
    /// keep their pages (no reload), but their web content processes give back what
    /// they can rebuild: WebKit's suspension path (`prepareToSuspend`: a critical
    /// memory release — garbage collection, caches, decoded data, JIT code),
    /// immediately followed by a resume. Once per hiding, never for a process that
    /// also shows a page on screen, plays audio or captures. Switching back to such a
    /// tab then takes a few tens of ms longer, which beats swapping or sleeping tabs.
    /// `keeping`: the most recently shown background tabs that are left alone. `includingShown`: also the tabs on screen.
    func releaseHiddenTabMemory(hiddenFor seconds: TimeInterval = TabLifecycle.hiddenReleaseSeconds, keeping: Int = 0, includingShown: Bool = false) {
        let models = modelsProvider?() ?? []
        var whole = Set<ObjectIdentifier>()
        if keeping > 0 {
            let background = models.flatMap { model in model.allTabs.filter { $0.isLive && $0 !== model.selectedTab } }
            whole = Set(background.sorted { $0.idleSeconds < $1.idleSeconds }.prefix(keeping).map(ObjectIdentifier.init))
        }
        var onScreen = Set<pid_t>()
        for model in models {
            for tab in model.allTabs {
                guard let webView = tab.webView, webView.window != nil || tab === model.selectedTab || tab.keepAlive,
                      let pid = TaskManager.webProcessID(webView) else { continue }
                onScreen.insert(pid)
            }
        }
        var released = Set<pid_t>()
        for model in models {
            for tab in model.allTabs where (includingShown || tab !== model.selectedTab) && !tab.memoryReleased && !isPinnedAlive(tab) && !whole.contains(ObjectIdentifier(tab)) {
                guard let webView = tab.webView, includingShown || webView.window == nil, !tab.isAudible, !tab.isInPictureInPicture,
                      includingShown || tab.idleSeconds >= seconds,
                      let pid = TaskManager.webProcessID(webView), includingShown || !onScreen.contains(pid) else { continue }
                if WebKitPrivate.isPlayingAudio(webView) || webView.cameraCaptureState != .none
                    || webView.microphoneCaptureState != .none { continue }
                if tab !== model.selectedTab { tab.memoryReleased = true }   // the shown one may be released again at the next display sleep
                if released.insert(pid).inserted { WebKitPrivate.releaseProcessMemory(webView) }
            }
        }
    }

    /// Memory of the web content process showing `webView` (shared with its popups).
    static func footprint(of webView: WKWebView) -> UInt64? {
        #if DEBUG
        if let override = footprintOverride { return override(webView) }
        #endif
        return TaskManager.webProcessID(webView).flatMap { TaskManager.usage(of: $0)?.footprint }
    }

    #if DEBUG
    /// Self-tests: pretend the kernel's pressure level (nil: the real one).
    static var pressureLevelOverride: Int32?

    /// Self-tests: pretend web content footprints.
    var footprintOverrideForTesting: ((WKWebView) -> UInt64?)? {
        get { Self.footprintOverride }
        set { Self.footprintOverride = newValue }
    }
    private static var footprintOverride: ((WKWebView) -> UInt64?)?
    #endif
}
