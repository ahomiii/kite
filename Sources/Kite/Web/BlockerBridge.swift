import WebKit
import BlockerKit

/// The app's only contact point with BlockerKit (ClamBlock's lists and engine).
@MainActor
final class BlockerBridge {
    private let blocker: ContentBlocker = {
        // Kite's scripts run in every frame anyway, so the blocker's own ones share their world (not the
        // filter lists' scriptlets: those must never be where the password script is).
        ContentBlocker.ownScriptsWorld = FeatureWorld.world
        return .shared
    }()
    /// Web views whose blocked count changed, mapped back to tabs by the delegate.
    var onBlockedCountChanged: ((WKWebView, Int) -> Void)?

    func start() {
        blocker.onBlockedCountChanged = { [weak self] webView, count in self?.onBlockedCountChanged?(webView, count) }
        // Research bench only (KITE_BENCH_BLOCKER_DIR): another set of bundled lists, for A/B runs of list layouts.
        var resources = Bench.enabled ? ProcessInfo.processInfo.environment["KITE_BENCH_BLOCKER_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } : nil
        #if DEBUG
        // A debug binary outside Kite.app: the source tree's lists (AppPaths.bundledResource).
        if resources == nil, Bundle.main.resourceURL.map({ !FileManager.default.fileExists(atPath: $0.appendingPathComponent("Blocker").path) }) ?? true {
            resources = AppPaths.bundledResource("Blocker")
        }
        #endif
        blocker.start(appSupportDirectory: Self.directory,
                      options: .init(resourceDirectory: resources, automaticUpdates: resources == nil,
                                     blocksCookieNotices: Preferences.shared.blockCookieBanners,
                                     workerExecutable: Bundle.main.executableURL,
                                     stripsTrackingParameters: Preferences.shared.stripTrackingParameters,
                                     blocksCloakedTrackers: Preferences.shared.blockCloakedTrackers))
        // `-KiteBlockerUpdateAfter <seconds>` (launch argument only; scripts/blocker-compare/youtube-ads.py
        // --update-after): checks the online filter lists that long after launch, so a test can
        // have pages open while the new lists are swapped in. Says when it is done on stderr.
        if let delay = LaunchArguments.string("KiteBlockerUpdateAfter").flatMap(Double.init), delay >= 0 {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                let outcome = await ContentBlocker.shared.checkForUpdates(force: true)
                FileHandle.standardError.write(Data("KiteBlockerUpdateAfter: \(outcome) at \(Date().timeIntervalSince1970)\n".utf8))
            }
        }
        // Chromium tabs: uBlock Origin with the same lists, rules and per-site switches (no-op in WebKit mode).
        ChromiumBlocker.shared.blockerKitDidStart()
        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let blocker = ContentBlocker.shared
                if blocker.blocksCookieNotices != Preferences.shared.blockCookieBanners {
                    blocker.blocksCookieNotices = Preferences.shared.blockCookieBanners
                }
                if blocker.stripsTrackingParameters != Preferences.shared.stripTrackingParameters {
                    blocker.stripsTrackingParameters = Preferences.shared.stripTrackingParameters
                }
                if blocker.blocksCloakedTrackers != Preferences.shared.blockCloakedTrackers {
                    blocker.blocksCloakedTrackers = Preferences.shared.blockCloakedTrackers
                }
            }
        }
    }

    /// Shared by all profiles (compiled lists are large; Features/Profiles). A
    /// `-KiteDataDir` run (tests, benchmarks) keeps its own, so it never reads or
    /// writes the user's lists, allowlist or update state.
    static var directory: URL {
        (AppPaths.isOverridden ? AppPaths.support : ProfileContext.root).appendingPathComponent("Blocker", isDirectory: true)
    }

    func attach(to controller: WKUserContentController, isPrivate: Bool = false) { blocker.attach(to: controller, isPrivate: isPrivate) }
    func detach(from controller: WKUserContentController) { blocker.detach(from: controller) }
    func forget(_ controller: WKUserContentController) { blocker.forget(controller) }

    func prepareMainFrame(url: URL, in controller: WKUserContentController) {
        guard Preferences.shared.adBlocking else { return blocker.finishLink(in: controller) }
        #if DEBUG || KITE_BENCH
        let start = DispatchTime.now().uptimeNanoseconds
        defer { BenchNavCost.prepares.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6) }
        #endif
        blocker.prepareMainFrame(url: url, in: controller)
    }

    /// `decidePolicyFor navigationAction`, every frame: the lists' redirect actions (`$redirect`
    /// stand-ins, `$removeparam`) and the tracking-parameter list may act in the page about to load.
    /// "Remove tracking from links" works on its own: with ad blocking off only that list does.
    func prepare(_ preferences: WKWebpagePreferences, for action: WKNavigationAction, in webView: WKWebView) {
        guard Preferences.shared.adBlocking else { return blocker.prepareLink(preferences, for: action, in: webView) }
        blocker.prepare(preferences, for: action, in: webView)
    }

    /// A main-frame navigation to a known tracking redirector: where it really goes (load that instead). Part of
    /// "Remove tracking from links", with ad blocking on or off.
    func debouncedURL(for action: WKNavigationAction) -> URL? { blocker.debouncedURL(for: action) }

    /// The URL scheme BlockerKit answers `$redirect` stand-ins on; every configuration, before its web view.
    static func registerResources(on configuration: WKWebViewConfiguration) { ContentBlocker.registerResources(on: configuration) }

    /// `isPrivate`: as private windows see it (their session-only choices included).
    func isEnabled(for host: String, isPrivate: Bool = false) -> Bool { blocker.isEnabled(for: host, isPrivate: isPrivate) }
    func setEnabled(_ enabled: Bool, for host: String) { blocker.setEnabled(enabled, for: host) }
    /// `persistent: false` for private windows: kept in memory only (cleared with the last private window).
    func setEnabled(_ enabled: Bool, for host: String, persistent: Bool) { blocker.setEnabled(enabled, for: host, persistent: persistent) }
    func clearSessionOverrides() { blocker.clearSessionOverrides() }
    /// The site (registrable domain) the per-site toggle applies to.
    static func site(for host: String) -> String { ContentBlocker.site(for: host) }
    var disabledSites: [String] { blocker.disabledSiteList }
    var totalBlocked: Int { blocker.lifetimeBlockedCount }
    var isReady: Bool { blocker.isReady }
    /// Returns once the native rule lists are compiled or looked up (at once if they are).
    func whenReady() async { await blocker.whenReady() }

    func shouldAllowPopup(url: URL, opener: URL?, isPrivate: Bool = false) -> Bool {
        !Preferences.shared.adBlocking || blocker.shouldAllowPopup(url: url, opener: opener, isPrivate: isPrivate)
    }

    func isBlockedLoad(_ error: Error) -> Bool { ContentBlocker.isContentBlockerError(error) }
    /// "Visit anyway" on the blocked-page screen: no blocking on `host`'s site until Kite quits.
    func allowUntilQuit(_ host: String, isPrivate: Bool) { blocker.allowUntilQuit(host, isPrivate: isPrivate) }

    func resetCount(for webView: WKWebView) { blocker.resetBlockedCount(for: webView) }
    func blockedCount(for webView: WKWebView) -> Int { blocker.blockedCount(for: webView) }

    func ruleListAction(_ webView: WKWebView, identifier: String, action: NSObject, url: URL) {
        blocker.webView(webView, contentRuleListWithIdentifier: identifier, performedAction: action, forURL: url)
    }

    func checkForUpdates() async { _ = await blocker.checkForUpdates(force: true) }

    /// Settings ▸ Shields: filter-list status.
    var status: [String: Any] {
        let metrics = blocker.metrics
        var out: [String: Any] = ["ready": blocker.isReady, "rules": metrics.nativeRuleCount,
                                  "lists": metrics.nativeListCount, "origin": metrics.rulesOrigin,
                                  "filterLists": ContentBlocker.filterListNames.map { ["name": $0.name, "component": $0.component] },
                                  "cookieNotices": blocker.blocksCookieNotices]
        if let date = blocker.lastUpdateCheck { out["lastCheck"] = date.timeIntervalSince1970 * 1000 }
        if let date = metrics.rulesUpdated { out["listsUpdated"] = date.timeIntervalSince1970 * 1000 }
        if metrics.droppedInvalidRules > 0 { out["droppedRules"] = metrics.droppedInvalidRules }
        return out
    }

    /// Settings ▸ Shields ▸ Update now. Returns a sentence for the page.
    func updateLists() async -> String {
        switch await blocker.checkForUpdates(force: true) {
        case .updated: "Filter lists updated"
        case .unchanged: "Filter lists are up to date"
        case .notDue: "Filter lists were checked recently"
        case .busy: "Already checking for updates"
        case .failed(let message): "Couldn’t update the filter lists: \(message)"
        }
    }
}

/// The per-site ad-blocker switch every preset puts in its site menu / site-info
/// popover (there is no toolbar button: the blocker works silently). Also used by
/// Settings ▸ Shields (exceptions list) and the agent API's `shields` tool.
@MainActor
enum SiteBlocking {
    /// Posted after a site's blocking changed (same name the presets already observe).
    static let didChange = Notification.Name("BraveShieldsDidChange")

    /// The http(s) host of the tab's page, nil for internal pages, files and new tabs.
    static func host(of tab: Tab?) -> String? {
        guard let url = tab?.displayURL ?? tab?.url, let scheme = url.scheme?.lowercased(),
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

    /// Turns blocking on/off for the tab's site (for this session only in private
    /// windows) and reloads the tab so the page loads with the new setting.
    static func set(_ on: Bool, for tab: Tab) {
        guard isAvailable(for: tab), let host = host(of: tab) else { return }
        WebEngine.shared.blocker.setEnabled(on, for: host, persistent: !tab.isPrivate)
        NotificationCenter.default.post(name: didChange, object: nil)
        guard EngineMode.running != .webkit else { return tab.reload() }
        // With Chromium running, its uBlock Origin gets the change first (a few ms), then the page reloads with it.
        Task { @MainActor in
            await ChromiumBlocker.shared.synced()
            tab.reload()
        }
    }

    static func toggle(for tab: Tab) { set(!isOn(for: tab), for: tab) }

    /// "Turn Off Ad Blocker for <site>" / "Turn On …", or nil where it doesn't apply.
    static func menuTitle(for tab: Tab?) -> String? {
        guard isAvailable(for: tab), let site = site(of: tab) else { return nil }
        return isOn(for: tab) ? "Turn Off Ad Blocker for \(site)" : "Turn On Ad Blocker for \(site)"
    }
}
