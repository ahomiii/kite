import UIKit
import WebKit

/// Keeps memory low without surprising the user (iOS kills, "jetsams", processes that use
/// too much, which loses tabs). Ported from the Mac app (Sources/Kite/Web/TabLifecycle.swift)
/// and measured in docs/ios-performance.md:
///
/// - **Idle clock**: a tab's idle time starts when it leaves the screen and only counts while
///   the app is in the foreground (a night in the background doesn't make every tab "unused
///   for 8 hours"). Background tabs unused for `Preferences.tabSleepMinutes` drop their web
///   view (they reload where they were when shown again).
/// - **Back/forward caches**: a hidden tab's cache (earlier pages kept for an instant Back,
///   for another site a whole suspended web content process) is dropped 2 minutes after it
///   was hidden; the tab on screen keeps it for 5 minutes after its last navigation.
/// - **No idle timer**: one one-shot timer, set for the next of those deadlines only (none
///   when nothing is due) and never while the app is in the background.
/// - **Protections** (`protection`, the Mac's rules): a tab is never slept while it is on
///   screen, plays or records, or shows picture in picture (*hard*); one the user typed into,
///   showing a PDF, heard in the last minute or still loading (*soft*) never sleeps by the
///   clock, and under memory pressure only after every unprotected tab.
/// - **Memory warning** (UIKit's, or the kernel's pressure source): back/forward caches, the
///   spare web view, URL cache and decoded snapshots go, and **one** hidden tab sleeps: not
///   protected, unused for `pressureIdleSeconds`, the least recently used first. While the
///   kernel's level stays critical, one more every `criticalStepSeconds`, at most half of the
///   hidden live tabs per episode (`beginCriticalRelief`). Before, every hidden tab slept at the
///   first warning, also the one left a few seconds ago (iOS reclaims suspended web content
///   processes itself when it must, those become records too). "Never" keeps every tab. The
///   Mac first asks hidden tabs' processes to release memory (WebKit's suspension path); on
///   iOS that freed nothing (hidden tabs' processes are already suspended, and WebKit runs
///   that release when it suspends them), so it isn't done.
/// - **Background**: the spare web view, the URL cache and decoded snapshots go, the selected
///   tabs are stamped as last used now (WebKit itself releases its processes' memory when
///   the app is suspended).
/// - **Jetsam**: a web content process that died is restarted for the tab on screen (later
///   if the app is in the background, never in a crash loop); a hidden tab becomes a record.
@MainActor
final class TabLifecycle {
    static let shared = TabLifecycle()

    /// Every open window's tabs (registered by BrowserViewController).
    private let stores = NSHashTable<AnyObject>.weakObjects()
    private var storeObservers: [ObjectIdentifier: UUID] = [:]
    private var timer: Timer?

    /// A hidden tab keeps its back/forward cache this long (foreground seconds); the tab on
    /// screen this long after its last navigation.
    static let backForwardCacheHiddenSeconds: TimeInterval = 120
    static let backForwardCacheSeconds: TimeInterval = 300

    // MARK: Per-tab state (foreground-clock times)

    private struct State {
        var hiddenAt: TimeInterval?
        var lastCommit: TimeInterval?
        var backForwardCacheCleared = false
        var crashes: [TimeInterval] = []
        var reloadWhenActive = false
    }

    private var states: [UUID: State] = [:]
    private var visible: [ObjectIdentifier: UUID] = [:]

    // MARK: The foreground clock

    private var foregroundAccumulated: TimeInterval = 0
    private var foregroundSince: TimeInterval?
    private var lastWarning: TimeInterval?
    private var pressureSource: DispatchSourceMemoryPressure?

    /// Seconds the app has been in the foreground since launch (monotonic).
    var clock: TimeInterval {
        foregroundAccumulated + (foregroundSince.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0)
    }

    private var isInBackground = false

    /// FeatureList: hooks into commits, the app's lifecycle and memory pressure.
    static func install() { shared.start() }

    private func start() {
        isInBackground = UIApplication.shared.applicationState == .background
        if !isInBackground { foregroundSince = ProcessInfo.processInfo.systemUptime }
        WebHooks.shared.didCommit.append { tab in TabLifecycle.shared.didCommit(tab) }
        AppLifecycle.shared.onDidEnterBackground { TabLifecycle.shared.didEnterBackground() }
        AppLifecycle.shared.onWillEnterForeground { TabLifecycle.shared.willEnterForeground() }
        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { note in
            guard (note.userInfo?["key"] as? String) == Preferences.Key.tabSleepMinutes else { return }
            MainActor.assumeIsolated { TabLifecycle.shared.reschedule() }
        }
        // `.normal` too: the level's way back ends a critical episode.
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak source] in
            MainActor.assumeIsolated {
                guard let event = source?.data else { return }
                TabLifecycle.shared.pressureEvent(event)
            }
        }
        source.resume()
        pressureSource = source
        // Snapshot files of tabs that no longer exist, well after launch.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
            MainActor.assumeIsolated {
                let live = Set(TabLifecycle.shared.allStores.flatMap { $0.allTabs.map(\.id) })
                SnapshotStore.shared.pruneOrphans(keeping: live)
            }
        }
    }

    func register(_ store: TabStore) {
        guard !stores.contains(store) else { return }
        stores.add(store)
        let id = ObjectIdentifier(store)
        visible[id] = store.selected?.id
        storeObservers[id] = store.observe { [weak store] event in
            guard let store else { return }
            TabLifecycle.shared.storeEvent(event, in: store)
        }
    }

    var allStores: [TabStore] { stores.allObjects.compactMap { $0 as? TabStore } }
    var hasTimerForBench: Bool { timer?.isValid ?? false }

    /// Tabs on screen in some window right now.
    private var visibleTabs: Set<UUID> { Set(allStores.compactMap { $0.selected?.id }) }

    // A close can happen in another group or mode without a visible list event.
    // Moving a tab between windows, by contrast, must keep its snapshot.
    func closed(_ tab: Tab) {
        states[tab.id] = nil
        SnapshotStore.shared.remove(tab.id)
        reschedule()
    }

    private func storeEvent(_ event: TabStore.Event, in store: TabStore) {
        let id = ObjectIdentifier(store)
        switch event {
        case .selected, .modeChanged, .reset:
            let now = store.selected?.id
            guard now != visible[id] else { return }
            if let previous = visible[id] { states[previous, default: State()].hiddenAt = clock }
            if let now { states[now, default: State()].hiddenAt = nil }
            visible[id] = now
            reschedule()
        case .removed:
            reschedule()
        case .tab(let tab, .webView):
            if tab.hasWebView {
                states[tab.id, default: State()].backForwardCacheCleared = false
                if tab.id != visible[id], states[tab.id]?.hiddenAt == nil { states[tab.id]?.hiddenAt = clock }
            }
            reschedule()
        default:
            break
        }
    }

    private func didCommit(_ tab: Tab) {
        if let webView = tab.webView { WebEngine.shared.didCommit(webView) }
        states[tab.id, default: State()].lastCommit = clock
        states[tab.id]?.backForwardCacheCleared = false
        reschedule()
    }

    // MARK: Protections

    /// What keeps a hidden tab from sleeping. `hard`: never (on screen, plays or records, picture
    /// in picture or video fullscreen). `soft`: not by the clock, and under memory pressure only
    /// after every unprotected tab (the user typed into it, it shows a PDF, it played sound in the
    /// last minute, it is still loading).
    enum Protection: Int, Comparable {
        case none, soft, hard
        static func < (a: Protection, b: Protection) -> Bool { a.rawValue < b.rawValue }
    }

    /// A tab heard this recently counts as playing (paused between two tracks or videos).
    static let audioGraceSeconds: TimeInterval = 60
    /// A main-frame load counts as "loading" this long; a page that never finishes is not protected forever.
    static let loadingGraceSeconds: TimeInterval = 120

    func protection(of tab: Tab) -> Protection {
        if visibleTabs.contains(tab.id) || Self.isHardProtected(tab) { return .hard }
        let now = ProcessInfo.processInfo.systemUptime
        if tab.hadUserEdits || tab.showsPDF { return .soft }
        if let ended = tab.audibleEndedAt, now - ended < Self.audioGraceSeconds { return .soft }
        if tab.isLoading, now - tab.loadStartedAt < Self.loadingGraceSeconds { return .soft }
        return .none
    }

    /// Plays or records, or has picture in picture / video fullscreen open.
    private static func isHardProtected(_ tab: Tab) -> Bool {
        if tab.isAudible || tab.isInPictureInPicture { return true }
        guard let webView = tab.webView else { return false }
        if WebKitPrivate.isPlayingAudio(webView) { return true }
        if webView.cameraCaptureState != .none || webView.microphoneCaptureState != .none { return true }
        return !WebKitPrivate.allMediaPresentationsClosed(webView)
    }

    private func canSleep(_ tab: Tab) -> Bool { tab.hasWebView && protection(of: tab) == .none }

    /// A tab of a list not on screen (another tab group) may drop its web view: not while
    /// it plays audio, uses the camera or microphone, or shows picture in picture.
    static func canSleepOffScreen(_ tab: Tab) -> Bool { tab.hasWebView && !isHardProtected(tab) }

    // MARK: Timer

    /// The next moment (foreground clock) something is due, nil if nothing ever will be.
    private func nextDue() -> TabsDue? {
        let minutes = Preferences.shared.tabSleepMinutes
        let onScreen = visibleTabs
        var next: TimeInterval?
        func consider(_ time: TimeInterval) { next = min(next ?? time, time) }
        for store in allStores {
            for tab in store.allTabs where tab.hasWebView {
                let state = states[tab.id] ?? State()
                if onScreen.contains(tab.id) {
                    if !state.backForwardCacheCleared, let commit = state.lastCommit { consider(commit + Self.backForwardCacheSeconds) }
                } else {
                    let hidden = state.hiddenAt ?? clock
                    if !state.backForwardCacheCleared { consider(hidden + Self.backForwardCacheHiddenSeconds) }
                    if minutes > 0 {
                        // Overdue but protected (playing, typed into…): looked at again in a while,
                        // not in a one-second loop.
                        let due = hidden + TimeInterval(minutes) * 60
                        consider(due > clock ? due : clock + Self.protectedRecheckSeconds)
                    }
                }
            }
        }
        return next.map(TabsDue.init)
    }

    private struct TabsDue { let time: TimeInterval }

    /// A tab whose sleep is due but protected is looked at again this much later.
    static let protectedRecheckSeconds: TimeInterval = 120

    /// Sets the one-shot timer for the next deadline (or none).
    func reschedule() {
        timer?.invalidate()
        timer = nil
        guard !isInBackground, let due = nextDue() else { return }
        let interval = max(1, due.time - clock)
        let timer = Timer(timeInterval: interval, repeats: false) { _ in
            MainActor.assumeIsolated { TabLifecycle.shared.timerFired() }
        }
        // Let the system coalesce it with other wakeups; nothing here is urgent.
        timer.tolerance = min(60, max(5, interval * 0.25))
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func timerFired() {
        timer = nil
        sweep()
        trimBackForwardCaches()
        reschedule()
    }

    /// Sleeps hidden tabs idle longer than the user's setting (0: never).
    func sweep() {
        let minutes = Preferences.shared.tabSleepMinutes
        guard minutes > 0 else { return }
        let limit = TimeInterval(minutes) * 60
        let now = clock
        for store in allStores {
            for tab in store.allTabs where canSleep(tab) {
                if let hidden = states[tab.id]?.hiddenAt, now - hidden >= limit { tab.sleep() }
            }
        }
    }

    /// Drops back/forward caches nobody is likely to use any more (`all`: every tab's).
    func trimBackForwardCaches(all: Bool = false) {
        let now = clock
        let onScreen = visibleTabs
        for store in allStores {
            for tab in store.allTabs {
                guard let webView = tab.webView else { continue }
                var state = states[tab.id] ?? State()
                guard !state.backForwardCacheCleared else { continue }
                let due: Bool
                if all { due = true }
                else if onScreen.contains(tab.id) { due = state.lastCommit.map { now - $0 >= Self.backForwardCacheSeconds - 1 } ?? false }
                else { due = now - (state.hiddenAt ?? now) >= Self.backForwardCacheHiddenSeconds - 1 }
                guard due else { continue }
                WebKitPrivate.clearBackForwardCache(webView)
                state.backForwardCacheCleared = true
                states[tab.id] = state
            }
        }
    }

    // MARK: Memory

    /// Caches that cost no reload: back/forward caches, the spare web view, URL cache,
    /// decoded snapshots.
    func releaseMemory() {
        WebEngine.shared.dropSpareWebView()
        trimBackForwardCaches(all: true)
        URLCache.shared.removeAllCachedResponses()
        TabSnapshots.trimMemory()
    }

    /// The kernel's memory-pressure source (`.normal`, `.warning`, `.critical`: once per level change).
    private func pressureEvent(_ event: DispatchSource.MemoryPressureEvent) {
        dispatchLevel = event
        if event.contains(.critical) { handleMemoryWarning(critical: true) }
        else if event.contains(.warning) { handleMemoryWarning() }
        else { endCriticalRelief() }
    }

    /// `applicationDidReceiveMemoryWarning` and the kernel's memory-pressure source (both
    /// arrive for one event: handled once). The caches go, then one hidden tab sleeps
    /// (`sleepOneUnderPressure`); a critical level starts an episode that sleeps one more every
    /// `criticalStepSeconds` while it lasts.
    func handleMemoryWarning(critical: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        let repeated = lastWarning.map { now - $0 < 2 } ?? false
        if !repeated {
            lastWarning = now
            Preloader.memoryPressure()
            releaseMemory()
        }
        if critical {
            if criticalTimer == nil { beginCriticalRelief() }   // its first step sleeps one tab
        } else if !repeated {
            sleepOneUnderPressure()
        }
        reschedule()
    }

    // MARK: Under pressure, one tab at a time

    /// Under memory pressure, hidden tabs unused this long (foreground clock) may sleep: a tab
    /// left a few minutes ago is likely to be wanted back.
    static let pressureIdleSeconds: TimeInterval = 5 * 60
    /// While pressure stays critical, one more tab sleeps this often (Chrome: 5 s, Firefox: 10 s).
    static let criticalStepSeconds: TimeInterval = 5
    private var criticalTimer: Timer?
    /// Tabs slept in the current critical episode, and the most it may sleep: half of the hidden
    /// live tabs when it began (the pressure may come from another app Kite cannot relieve).
    private(set) var criticalEpisodeSleeps = 0
    private(set) var criticalEpisodeCap = 0
    var criticalReliefActive: Bool { criticalTimer != nil }
    /// The level the memory-pressure source last reported.
    private var dispatchLevel: DispatchSource.MemoryPressureEvent = .normal

    /// Critical pressure: one tab sleeps now, then one per `criticalStepSeconds` while the level
    /// stays critical. The timer exists only during an episode.
    func beginCriticalRelief() {
        guard criticalTimer == nil, Preferences.shared.tabSleepMinutes > 0 else { return }   // "Never": not under pressure either
        criticalEpisodeSleeps = 0
        let onScreen = visibleTabs
        let hidden = allStores.reduce(0) { sum, store in sum + store.allTabs.filter { $0.hasWebView && !onScreen.contains($0.id) }.count }
        criticalEpisodeCap = max(1, hidden / 2)
        guard sleepOneUnderPressure() else { return }
        criticalEpisodeSleeps = 1
        let timer = Timer(timeInterval: Self.criticalStepSeconds, repeats: true) { _ in
            MainActor.assumeIsolated { TabLifecycle.shared.criticalReliefTick() }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        criticalTimer = timer
    }

    /// One step of an episode: stops once the level is no longer critical, the cap is reached or
    /// no tab may sleep.
    func criticalReliefTick() {
        guard isCritical, criticalEpisodeSleeps < criticalEpisodeCap, sleepOneUnderPressure() else {
            endCriticalRelief()
            return
        }
        criticalEpisodeSleeps += 1
    }

    func endCriticalRelief() {
        criticalTimer?.invalidate()
        criticalTimer = nil
    }

    /// The kernel's level (`kern.memorystatus_vm_pressure_level`: 4 = critical) when this process
    /// may read it, else the last level the pressure source reported.
    private var isCritical: Bool {
        #if DEBUG
        if let level = Self.pressureLevelOverride { return level >= 4 }
        #endif
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0, level > 0 { return level >= 4 }
        return dispatchLevel.contains(.critical)
    }

    /// Sleeps the best candidate (`pressureCandidates`); false when there is none.
    @discardableResult
    func sleepOneUnderPressure() -> Bool {
        guard Preferences.shared.tabSleepMinutes > 0, let tab = pressureCandidates().first else { return false }
        tab.sleep()
        return !tab.hasWebView
    }

    /// Who sleeps first under pressure: never a tab on screen, one used in the last
    /// `pressureIdleSeconds`, or one with a hard protection; soft-protected tabs only after every
    /// other one; then the least recently used.
    func pressureCandidates() -> [Tab] {
        let now = clock
        var candidates: [(tab: Tab, rank: Int, hidden: TimeInterval)] = []
        for store in allStores {
            for tab in store.allTabs where tab.hasWebView {
                guard let hidden = states[tab.id]?.hiddenAt, now - hidden >= Self.pressureIdleSeconds else { continue }
                let level = protection(of: tab)
                guard level != .hard else { continue }
                candidates.append((tab, level.rawValue, hidden))
            }
        }
        candidates.sort { a, b in a.rank != b.rank ? a.rank < b.rank : a.hidden < b.hidden }
        return candidates.map(\.tab)
    }

    #if DEBUG
    /// Tests: pretend the kernel's pressure level (nil: the real one).
    static var pressureLevelOverride: Int32?
    /// Tests: the tab left the screen `seconds` ago (foreground clock).
    func setHiddenForTesting(_ tab: Tab, secondsAgo seconds: TimeInterval) { states[tab.id, default: State()].hiddenAt = clock - seconds }
    /// Tests: forget the last warning (warnings within 2 s count as one).
    func resetWarningForTesting() { lastWarning = nil; endCriticalRelief() }
    #endif

    // MARK: Background

    private func didEnterBackground() {
        if let since = foregroundSince {
            foregroundAccumulated += ProcessInfo.processInfo.systemUptime - since
            foregroundSince = nil
        }
        isInBackground = true
        timer?.invalidate()
        timer = nil
        // The tab on screen was in use until now.
        for store in allStores { store.selected?.lastActive = Date() }
        // (WebKit's process throttler itself makes every web content process release memory
        // when the app is suspended.)
        WebEngine.shared.dropSpareWebView()
        URLCache.shared.removeAllCachedResponses()
        TabSnapshots.trimMemory()
    }

    private func willEnterForeground() {
        isInBackground = false
        foregroundSince = ProcessInfo.processInfo.systemUptime
        for store in allStores {
            store.selected?.lastActive = Date()
            if let tab = store.selected, states[tab.id]?.reloadWhenActive == true {
                states[tab.id]?.reloadWhenActive = false
                tab.webView?.reload()
            }
        }
        reschedule()
    }

    // MARK: Web content process ended

    /// `webViewWebContentProcessDidTerminate` (jetsam or a crash).
    func webContentProcessDidTerminate(_ tab: Tab) {
        guard tab.webView != nil else { return }
        guard visibleTabs.contains(tab.id) else {
            // Off screen: a record again; it reloads where it was when shown.
            tab.sleep()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        var state = states[tab.id] ?? State()
        state.crashes = state.crashes.filter { now - $0 < 60 } + [now]
        defer { states[tab.id] = state }
        if isInBackground || UIApplication.shared.applicationState == .background {
            // iOS reclaims background apps' web content first; reload once the user is back.
            state.reloadWhenActive = true
            return
        }
        // A page that keeps crashing its process isn't reloaded in a loop (reload by hand).
        guard state.crashes.count < 3 else { return }
        tab.webView?.reload()
    }
}
