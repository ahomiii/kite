import WebKit
import BlockerKit

/// The app's only contact point with BlockerKit (the same engine and lists as the Mac
/// app: Brave's default lists, EasyList Cookie, AdGuard scriptlets / extended CSS).
///
/// iOS differs from the Mac in one way: apps cannot start processes, so the lists compile
/// (first launch, a new rule set after an app update) and the daily update converts in
/// this process. BlockerKit does that off the main thread; afterwards this bridge hands
/// the freed memory back to the system (`relieveMemory`). See docs/ios-blocker.md.
@MainActor
final class BlockerBridge {
    private let blocker = ContentBlocker.shared
    var onBlockedCountChanged: ((WKWebView, Int) -> Void)?
    /// A request was blocked in a tab (`blockedURL`, the page's URL). Each blocked request
    /// once; the privacy report records these (batched, off the main thread).
    var onBlockedRequest: [(_ webView: WKWebView, _ blockedURL: URL, _ pageURL: URL?) -> Void] = []

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Blocker", isDirectory: true)
    }

    func start() {
        memory.record("start")
        blocker.onBlockedCountChanged = { [weak self] webView, count in
            (webView as? KiteWebView)?.tab?.blockedCount = count
            self?.onBlockedCountChanged?(webView, count)
        }
        blocker.onRulesChanged = { [weak self] in
            // A list update was converted, compiled and swapped in (in this process).
            self?.relieveMemory(after: "update", delay: 2)
        }
        // iOS has no worker process: compiles run in this process (first launch, updates).
        blocker.start(appSupportDirectory: Self.directory,
                      options: .init(blocksCookieNotices: Preferences.shared.blockCookieBanners,
                                     blocksCloakedTrackers: Preferences.shared.blockCloakedTrackers))
        if !blocker.isSettled {
            #if DEBUG
            // From 1 s after launch: the launch's own work (first frame, first web view) is not the blocker's.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                MainActor.assumeIsolated { if self?.blocker.isSettled == false { self?.startupStallProbe() } }
            }
            #endif
            Task { @MainActor [weak self] in
                await ContentBlocker.shared.whenSettled()
                self?.startupSettled()
            }
        }
        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { [weak self] note in
            let key = note.userInfo?["key"] as? String
            MainActor.assumeIsolated { self?.preferencesChanged(key) }
        }
    }

    private func preferencesChanged(_ key: String?) {
        let preferences = Preferences.shared
        if key == nil || key == Preferences.Key.blockCookieBanners,
           blocker.blocksCookieNotices != preferences.blockCookieBanners {
            blocker.blocksCookieNotices = preferences.blockCookieBanners
        }
        if key == nil || key == "blockCloakedTrackers", blocker.blocksCloakedTrackers != preferences.blockCloakedTrackers {
            // On: the list compiles in this process (a few seconds), then its memory goes back.
            blocker.blocksCloakedTrackers = preferences.blockCloakedTrackers
            if preferences.blockCloakedTrackers { relieveMemory(after: "cname", delay: 10) }
        }
        if key == nil || key == Preferences.Key.adBlocking, preferences.adBlocking != adBlockingApplied {
            applyGlobalSwitch(preferences.adBlocking)
        }
    }

    /// The global switch (Settings ▸ Block Ads & Trackers): every open tab's controller
    /// loses or gets the lists and scripts at once; pages change at their next load.
    private var adBlockingApplied = Preferences.shared.adBlocking

    private func applyGlobalSwitch(_ on: Bool) {
        adBlockingApplied = on
        WebEngine.shared.dropSpareWebView()   // configured with the old setting
        for store in TabLifecycle.shared.allStores {
            for tab in store.allTabs {
                guard let webView = tab.webView else { continue }
                let controller = webView.configuration.userContentController
                if on {
                    blocker.attach(to: controller, isPrivate: tab.isPrivate)
                    if let url = webView.url { blocker.prepareMainFrame(url: url, in: controller) }
                } else {
                    blocker.detach(from: controller)
                    tab.blockedCount = 0
                }
            }
        }
        NotificationCenter.default.post(name: SiteBlocking.didChange, object: nil)
    }

    /// `isPrivate`: a private tab, where a site's switch counts for this session only.
    func attach(to controller: WKUserContentController, isPrivate: Bool) { blocker.attach(to: controller, isPrivate: isPrivate) }
    func detach(from controller: WKUserContentController) { blocker.detach(from: controller) }

    func prepareMainFrame(url: URL, in controller: WKUserContentController) {
        guard Preferences.shared.adBlocking else { return }
        blocker.prepareMainFrame(url: url, in: controller)
    }

    func isEnabled(for host: String, isPrivate: Bool = false) -> Bool { blocker.isEnabled(for: host, isPrivate: isPrivate) }
    func setEnabled(_ enabled: Bool, for host: String, persistent: Bool) { blocker.setEnabled(enabled, for: host, persistent: persistent) }
    func clearSessionOverrides() { blocker.clearSessionOverrides() }
    static func site(for host: String) -> String { ContentBlocker.site(for: host) }
    var disabledSites: [String] { blocker.disabledSiteList }
    var totalBlocked: Int { blocker.lifetimeBlockedCount }
    var isReady: Bool { blocker.isReady }
    func whenReady() async { await blocker.whenReady() }
    /// Start-up work over (native lists, engines, generic index, popup tables).
    var isSettled: Bool { blocker.isSettled }
    func whenSettled() async { await blocker.whenSettled() }
    func blockedCount(for webView: WKWebView) -> Int { blocker.blockedCount(for: webView) }

    func shouldAllowPopup(url: URL, opener: URL?, isPrivate: Bool = false) -> Bool {
        !Preferences.shared.adBlocking || blocker.shouldAllowPopup(url: url, opener: opener, isPrivate: isPrivate)
    }

    func isBlockedLoad(_ error: Error) -> Bool { ContentBlocker.isContentBlockerError(error) }
    func resetCount(for webView: WKWebView) { blocker.resetBlockedCount(for: webView) }

    /// WebKit's private delegate callback (a content rule list acted). Counted once per
    /// blocked request by BlockerKit; a count that went up is a new blocked request.
    func ruleListAction(_ webView: WKWebView, identifier: String, action: NSObject, url: URL) {
        let before = blocker.blockedCount(for: webView)
        blocker.webView(webView, contentRuleListWithIdentifier: identifier, performedAction: action, forURL: url)
        guard !onBlockedRequest.isEmpty, blocker.blockedCount(for: webView) > before else { return }
        let page = webView.url
        for handler in onBlockedRequest { handler(webView, url, page) }
    }

    // MARK: Updates

    /// Checks the online lists (Settings ▸ Update Now with `force`, the background refresh
    /// task without). The conversion and compile run in this process; their freed memory
    /// is handed back afterwards.
    func checkForUpdates(force: Bool) async -> ContentBlocker.UpdateOutcome {
        memory.record("update-begin")
        let outcome = await blocker.checkForUpdates(force: force)
        if outcome != .notDue, outcome != .busy { relieveMemory(after: "update-\(Self.describe(outcome))", delay: 0) }
        return outcome
    }

    static func describe(_ outcome: ContentBlocker.UpdateOutcome) -> String {
        switch outcome {
        case .updated: "updated"
        case .unchanged: "unchanged"
        case .notDue: "notDue"
        case .busy: "busy"
        case .failed: "failed"
        }
    }

    /// A sentence for Settings after "Update Now".
    func updateLists() async -> String {
        switch await checkForUpdates(force: true) {
        case .updated: "Filter lists updated"
        case .unchanged: "Filter lists are up to date"
        case .notDue: "Filter lists were checked recently"
        case .busy: "Already checking for updates"
        case .failed(let message): "Couldn’t update the filter lists: \(message)"
        }
    }

    /// Filter-list status for Settings.
    struct Status {
        var ready: Bool
        var rules: Int
        var lists: Int
        var bundled: Bool
        var listsUpdated: Date?
        var lastCheck: Date?
        var droppedRules: Int
        var filterLists: [(name: String, component: String)]
    }

    var status: Status {
        let metrics = blocker.metrics
        return Status(ready: blocker.isReady, rules: metrics.nativeRuleCount, lists: metrics.nativeListCount,
                      bundled: metrics.rulesOrigin != "downloaded", listsUpdated: metrics.rulesUpdated,
                      lastCheck: blocker.lastUpdateCheck, droppedRules: metrics.droppedInvalidRules,
                      filterLists: ContentBlocker.filterListNames)
    }

    var metrics: ContentBlocker.Metrics { blocker.metrics }
    var lastUpdateCheck: Date? { blocker.lastUpdateCheck }

    // MARK: Main-thread check (debug builds)

    /// The longest the main thread was unresponsive while the blocker started (compiled
    /// on a first launch), ms: a 50 ms timer, from 1 s after launch, measures how late it fires. Debug only.
    private(set) var startupMaxStallMilliseconds = 0.0
    private(set) var startupStallSamples = 0

    #if DEBUG
    private func startupStallProbe() {
        var expected = CACurrentMediaTime() + 0.05
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let now = CACurrentMediaTime()
                self.startupMaxStallMilliseconds = max(self.startupMaxStallMilliseconds, (now - expected) * 1000)
                self.startupStallSamples += 1
                expected = now + 0.05
                if self.blocker.isSettled { timer.invalidate() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }
    #endif

    // MARK: Memory (no worker process on iOS)

    /// Footprint milestones of the blocker's heavy work (MB), for diagnostics, tests and
    /// docs/ios-blocker.md. `KITE_BLOCKER_LOG=1` also prints them.
    let memory = MemoryLog()

    private func startupSettled() {
        let metrics = blocker.metrics
        memory.record("settled")
        memory.firstLaunchCompile = metrics.compiledNativeLists > 0
        // Only a compile (first launch, new rule set) or an engine build leaves freed
        // memory behind; a warm launch only looked things up.
        if metrics.compiledNativeLists > 0 || metrics.engineBuilt {
            relieveMemory(after: "startup", delay: 0)
        }
    }

    /// After a compile or update: BlockerKit already relieved malloc after each heavy step
    /// (`MemoryRelief`, measured); one last relief once everything is in place, recorded.
    /// Off the main thread. Measured in docs/ios-blocker.md.
    func relieveMemory(after label: String, delay: TimeInterval) {
        let memory = self.memory
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
            let before = BlockerBridge.footprint()
            let released = malloc_zone_pressure_relief(nil, 0)
            let after = BlockerBridge.footprint()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    memory.record("\(label)-before-relief", before)
                    memory.record("\(label)-after-relief", after, note: "\(released / 1_048_576) MB reported released")
                    memory.reliefRuns += 1
                }
            }
        }
    }

    /// BlockerKit's reliefs (compiles, engine builds, update conversion): footprint before / after.
    var reliefLog: [MemoryRelief.Entry] { MemoryRelief.log }

    /// The process's physical footprint and its peak (what jetsam counts), MB.
    nonisolated static func footprint() -> (current: Double, peak: Double) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, 0) }
        return (Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576)
    }

    @MainActor
    final class MemoryLog {
        struct Entry { var label: String; var footprint: Double; var peak: Double; var note: String? }
        private(set) var entries: [Entry] = []
        var firstLaunchCompile = false
        var reliefRuns = 0
        private let prints = ProcessInfo.processInfo.environment["KITE_BLOCKER_LOG"] == "1"

        func record(_ label: String, _ value: (current: Double, peak: Double)? = nil, note: String? = nil) {
            let value = value ?? BlockerBridge.footprint()
            entries.append(Entry(label: label, footprint: value.current, peak: value.peak, note: note))
            if entries.count > 64 { entries.removeFirst() }
            if prints {
                print(String(format: "KITE_BLOCKER %@ footprint %.1f MB peak %.1f MB%@", label, value.current, value.peak,
                             note.map { " (\($0))" } ?? ""))
            }
        }

        func last(_ label: String) -> Entry? { entries.last { $0.label == label } }
    }
}

/// The per-site ad-blocker switch (Safari's page menu ▸ website settings; the Mac's site
/// menus). Session-only in private tabs. Also used by Settings ▸ Exceptions.
@MainActor
enum SiteBlocking {
    /// Posted after a site's blocking (or the global switch) changed.
    static let didChange = Notification.Name("KiteSiteBlockingDidChange")

    /// The http(s) host of the tab's page, nil for internal pages, files and new tabs.
    static func host(of tab: Tab?) -> String? {
        guard let url = tab?.webView?.url ?? tab?.url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else { return nil }
        return host
    }

    /// Whether the switch applies: a web page, with ad blocking on in Settings.
    static func isAvailable(for tab: Tab?) -> Bool { Preferences.shared.adBlocking && host(of: tab) != nil }

    /// Blocking is on for the tab's site.
    static func isOn(for tab: Tab?) -> Bool {
        guard isAvailable(for: tab), let host = host(of: tab) else { return false }
        return WebEngine.shared.blocker.isEnabled(for: host, isPrivate: tab?.isPrivate ?? false)
    }

    /// The site (registrable domain) the switch applies to, e.g. `bbc.co.uk`.
    static func site(of tab: Tab?) -> String? { host(of: tab).map(BlockerBridge.site(for:)) }

    /// Turns blocking on/off for the tab's site (for this session only in private tabs)
    /// and reloads the tab so the page loads with the new setting.
    static func set(_ on: Bool, for tab: Tab) {
        guard isAvailable(for: tab), let host = host(of: tab) else { return }
        WebEngine.shared.blocker.setEnabled(on, for: host, persistent: !tab.isPrivate)
        NotificationCenter.default.post(name: didChange, object: tab)
        tab.reload()
    }

    static func toggle(for tab: Tab) { set(!isOn(for: tab), for: tab) }

    /// Settings ▸ Exceptions: turns blocking back on for a site (no tab involved).
    static func enable(site: String) {
        WebEngine.shared.blocker.setEnabled(true, for: site, persistent: true)
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    /// Settings ▸ Exceptions ▸ Add: turns blocking off for a site typed by the user.
    static func disable(site: String) {
        WebEngine.shared.blocker.setEnabled(false, for: site, persistent: true)
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    /// "Turn Off Ad Blocker for <site>" / "Turn On …", or nil where it doesn't apply.
    static func menuTitle(for tab: Tab?) -> String? {
        guard isAvailable(for: tab), let site = site(of: tab) else { return nil }
        return isOn(for: tab) ? "Turn Off Ad Blocker for \(site)" : "Turn On Ad Blocker for \(site)"
    }
}

/// The shield state of a tab, for the chromes (a badge / the page-menu button) and the
/// start page. Observe `Tab.Change.blocked` (count) and `SiteBlocking.didChange` (switch).
@MainActor
enum Shields {
    struct State: Equatable {
        /// A web page with the ad blocker on in Settings (the switch applies).
        var available: Bool
        /// Blocking is on for this page's site.
        var enabled: Bool
        /// Requests blocked on the current page.
        var blockedCount: Int
        /// The site the switch applies to (`bbc.co.uk`).
        var site: String?

        /// "12 blocked", "Ad Blocker off", or nil (nothing to show).
        var badgeText: String? {
            guard available else { return nil }
            if !enabled { return "Ad Blocker Off" }
            return blockedCount > 0 ? "\(blockedCount) blocked" : nil
        }
    }

    static func state(for tab: Tab?) -> State {
        State(available: SiteBlocking.isAvailable(for: tab), enabled: SiteBlocking.isOn(for: tab),
              blockedCount: tab?.blockedCount ?? 0, site: SiteBlocking.site(of: tab))
    }

    /// The page menu's Privacy Report subtitle (shown only when something was blocked).
    static func countSentence(_ count: Int) -> String {
        count == 1 ? "1 blocked on this page" : "\(count.formatted()) blocked on this page"
    }
}
