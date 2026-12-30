import AppKit
import BlockerKit
import CryptoKit
import os
import WebKit

/// Kite's ad blocking in Chromium tabs (docs/chromium-engine.md, "Ad blocking").
///
/// BlockerKit compiles Kite's lists for WebKit; Chromium tabs can't use that. Instead the engine runs Ardia's patched
/// uBlock Origin (a component extension of the profile) and this class configures it to block exactly as Kite
/// does: BlockerKit's filter lists (`ExternalBlocking.filterLists`: uBlock Origin's own copy where it ships one,
/// imported by URL otherwise), Kite's own rules, the cookie list's refusals and "Remove tracking from links" as
/// user filters, Kite's per-site switch as uBlock Origin's trusted sites, ad blocking off as "trust every site".
/// uBlock Origin keeps its lists up to date itself (checked hourly, as BlockerKit does).
///
/// Lifecycle: `start()` (at engine start, from the boot code and from `BlockerBridge.start`) holds the profile's
/// page loads, loads the extension and configures it, then lets the held loads go (the engine also lets them go
/// after 10 s). Every change of a setting, a site's switch or BlockerKit's lists configures it again; each call
/// runs `ChromiumBlockerScript` in uBlock Origin's own page, a hidden tab kept open while calls come in.
@MainActor
final class ChromiumBlocker {
    static let shared = ChromiumBlocker()
    private static let log = Logger(subsystem: "com.arturberkovics.kite", category: "ChromiumBlocker")

    /// The loaded extension's id (nil until loaded).
    private(set) var extensionId: String?
    /// The last configuration applied without an error.
    private(set) var isConfigured = false
    /// Why the last configuration failed (nil after one that worked).
    private(set) var lastError: String?

    private var started = false
    private var blockerKitStarted = false
    private var profile: ACProfile?
    private var holding = false
    private var page: ACTab?
    private var pageIdle: Task<Void, Never>?
    private var applying = false
    private var applyAgain = false
    private var applyScheduled = false
    private var syncWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var settingsSignature = ""
    private var cookieDownload: Task<Void, Never>?

    /// uBlock Origin's sites from the last sync, to tell a change made in uBlock Origin itself from one made in Kite.
    private static let syncedKey = "ChromiumBlocker.syncedSites"
    /// Whether the last configuration uBlock Origin took was "everything off" (it keeps its state across launches).
    private static let appliedOffKey = "ChromiumBlocker.appliedOff"

    // MARK: Lifecycle

    /// Hooks the blocker into the engine's start (now, if it has started). Does nothing in WebKit mode. Safe to call
    /// more than once; the boot code should call it before the first Chromium tab loads.
    func start() {
        guard EngineMode.running != .webkit, !started else { return }
        started = true
        ChromiumRuntime.shared.whenStarted { [weak self] runtime in self?.engineStarted(runtime) }
    }

    /// `BlockerBridge.start`: BlockerKit has its lists and allowlist; configure with them (until then page loads wait).
    func blockerKitDidStart() {
        guard EngineMode.running != .webkit, !blockerKitStarted else { return }
        blockerKitStarted = true
        let blocker = ContentBlocker.shared
        blocker.onSiteBlockingChanged = { [weak self] in self?.scheduleApply() }
        let previousRulesChanged = blocker.onRulesChanged
        blocker.onRulesChanged = { [weak self] in previousRulesChanged?(); self?.scheduleApply() }
        settingsSignature = Self.signature()
        NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let blocker = ChromiumBlocker.shared
                let now = Self.signature()
                guard now != blocker.settingsSignature else { return }
                blocker.settingsSignature = now
                blocker.scheduleApply()
            }
        }
        start()
        scheduleApply()
    }

    private func engineStarted(_ runtime: ChromiumRuntime) {
        guard let profile = runtime.defaultProfile else { return }
        self.profile = profile
        guard let source = EngineStore.uBlockDirectory else {
            Self.log.error("No uBlock Origin in the engine: Chromium tabs aren't blocked")
            return
        }
        let directory = Self.extensionDirectory(from: source)
        // Hold page loads while there is something to set up: ad blocking or link tracking on, or both off while
        // uBlock Origin may still be blocking (it was never switched off, or Kite stopped before it was).
        if Self.wantsBlocking || !UserDefaults.standard.bool(forKey: Self.appliedOffKey),
           let id = Self.extensionId(manifestIn: directory) {
            profile.holdNavigationsUntilRulesets?(of: id)
            holding = true
        }
        guard let id = profile.loadComponentExtension?(directory.path) ?? nil, !id.isEmpty else {
            Self.log.error("uBlock Origin didn't load from \(directory.path, privacy: .public)")
            releaseHold(error: "uBlock Origin didn't load")
            return
        }
        extensionId = id
        scheduleApply()
    }

    /// The folder the engine loads uBlock Origin from: the engine's own copy (Ardia's patched build; Kite needs no
    /// changes to it). Kept as one place should Kite ever need its own patched copy (`AppPaths.support/Chromium`).
    static func extensionDirectory(from source: URL) -> URL { source }

    /// An unpacked extension's id: from its manifest's `key` (what Chromium derives it from), nil without one.
    static func extensionId(manifestIn directory: URL) -> String? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("manifest.json")),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let key = manifest["key"] as? String, let der = Data(base64Encoded: key) else { return nil }
        let digest = SHA256.hash(data: der)
        let letters = Array("abcdefghijklmnop")
        return String(digest.prefix(16).flatMap { [letters[Int($0 >> 4)], letters[Int($0 & 0x0f)]] })
    }

    private func releaseHold(error: String? = nil) {
        guard holding else { return }
        holding = false
        if let error { profile?.releaseNavigationHold?(error) } else { profile?.releaseNavigationHoldReady?() }
    }

    // MARK: Counter

    /// From the Chromium tab's delegate (`tab:didBlockRequests:lastURL:`): `tabCount` requests uBlock Origin blocked
    /// in the tab's page since the engine's previous report. Feeds the tab's badge (`onBlockedCountChanged`) and the
    /// totals, as WebKit's blocked loads do. The tab layer resets the page's count at each main-frame navigation
    /// (`WebEngine.shared.blocker.resetCount(for:)`, as `TabWebDelegate` does for WebKit).
    func noteBlocked(tabCount: Int, url: String?, for webView: WKWebView) {
        guard tabCount > 0 else { return }
        ContentBlocker.shared.noteBlockedRequests(tabCount, in: webView)
    }

    // MARK: Applying Kite's settings

    /// Returns once uBlock Origin has the current settings, sites included (at once in WebKit mode or without the
    /// engine's blocker; at most `timeout`). `SiteBlocking.set` waits for it before reloading a tab.
    func synced(timeout: TimeInterval = 3) async {
        // Settings notifications reach the observer on a later main-queue turn (`queue: .main`): let a change
        // made just before this call schedule its apply first.
        for _ in 0..<2 { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
        guard EngineMode.running != .webkit, extensionId != nil, applying || applyScheduled else { return }
        let id = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            syncWaiters[id] = continuation
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                MainActor.assumeIsolated { ChromiumBlocker.shared.syncWaiters.removeValue(forKey: id)?.resume() }
            }
        }
    }

    private func finishWaiters() {
        let waiters = syncWaiters.values
        syncWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// Applies the current settings soon (calls within the same turn of the run loop are coalesced).
    func scheduleApply() {
        guard extensionId != nil, blockerKitStarted else { return }
        if applying { applyAgain = true; return }
        guard !applyScheduled else { return }
        applyScheduled = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                Task { @MainActor in await ChromiumBlocker.shared.applyNow() }
            }
        }
    }

    private func applyNow() async {
        applyScheduled = false
        guard let id = extensionId, !applying else { return }
        applying = true
        defer {
            applying = false
            if applyAgain { applyAgain = false; scheduleApply() } else { finishWaiters() }
        }
        let want = desiredConfiguration()
        guard let data = try? JSONSerialization.data(withJSONObject: want),
              let wantJSON = String(data: data, encoding: .utf8) else { return }
        let answer = await call("kite.apply(\(wantJSON))", extensionId: id, timeout: holding ? 9 : 20)
        switch answer {
        case .success(let value):
            isConfigured = true
            lastError = nil
            let result = value as? [String: Any] ?? [:]
            if let sites = result["sites"] as? [String] { UserDefaults.standard.set(sites, forKey: Self.syncedKey) }
            UserDefaults.standard.set(want["off"] as? Bool == true, forKey: Self.appliedOffKey)
            followUBlockOrigin(added: result["added"] as? [String] ?? [], removed: result["removed"] as? [String] ?? [])
            let changed = (result["changed"] as? [String] ?? []).joined(separator: ",")
            if !changed.isEmpty { Self.log.info("uBlock Origin configured (\(changed, privacy: .public))") }
            releaseHold()
        case .failure(let error):
            lastError = error.message
            Self.log.error("uBlock Origin not configured: \(error.message, privacy: .public)")
            releaseHold(error: error.message)
        }
    }

    /// Sites switched in uBlock Origin itself since the last sync (nothing in Kite does that today; an
    /// extension popup could): Kite's switch follows, so both stay the same.
    private func followUBlockOrigin(added: [String], removed: [String]) {
        guard !added.isEmpty || !removed.isEmpty else { return }
        let blocker = ContentBlocker.shared
        for site in added { blocker.setEnabled(false, for: site) }
        for site in removed { blocker.setEnabled(true, for: site) }
        NotificationCenter.default.post(name: SiteBlocking.didChange, object: nil)
    }

    private static var wantsBlocking: Bool {
        Preferences.shared.adBlocking || Preferences.shared.stripTrackingParameters
    }

    private static func signature() -> String {
        let p = Preferences.shared
        return [p.adBlocking, p.blockCookieBanners, p.stripTrackingParameters, p.blockCloakedTrackers].map { $0 ? "1" : "0" }.joined()
    }

    /// uBlock Origin's own copies of BlockerKit's lists (its `assets.json` keys). AdGuard Base is EasyList plus
    /// AdGuard's own rules, which uBlock Origin ships as two lists. Lists not here are imported by URL; a key the
    /// running uBlock Origin lacks falls back to the URL too.
    static let stockLists: [String: [String]] = [
        "adguard-base": ["easylist", "adguard-generic"],
        "easyprivacy": ["easyprivacy"],
        "ublock-filters": ["ublock-filters"],
        "ublock-privacy": ["ublock-privacy"],
        "ublock-badware": ["ublock-badware"],
        "ublock-quick-fixes": ["ublock-quick-fixes"],
        "ublock-unbreak": ["ublock-unbreak"],
        "peter-lowe": ["plowe-0"],
        "hufilter": ["HUN-0"],
        "easylist-cookie": ["fanboy-cookiemonster"],
    ]

    /// What `kite.apply` gets (see `ChromiumBlockerScript`): Kite's settings now.
    func desiredConfiguration() -> [String: Any] {
        let prefs = Preferences.shared
        let ads = prefs.adBlocking
        var stock: [[String: Any]] = []
        var imports: [String] = []
        var refusalLists: [ExternalBlocking.FilterList] = []
        if ads {
            for list in ExternalBlocking.filterLists {
                switch list.component {
                case ExternalBlocking.cookies: guard prefs.blockCookieBanners else { continue }
                case ExternalBlocking.cname: guard prefs.blockCloakedTrackers else { continue }
                default: break
                }
                if list.refusalsOnly { refusalLists.append(list); continue }
                if let keys = Self.stockLists[list.id] { stock.append(["keys": keys, "url": list.url.absoluteString]) }
                else { imports.append(list.url.absoluteString) }
            }
        }
        var filters = ["! Kite: written by Kite (ChromiumBlocker); changes here are replaced."]
        if ads {
            filters += ["! Kite's own rules (local-rules.txt)"] + ExternalBlocking.localRules()
            for list in refusalLists {
                let rules = cookieRefusals(for: list)
                filters += ["! \(list.name)"] + rules
            }
        }
        if prefs.stripTrackingParameters {
            filters += ["! Remove tracking from links: parameters"] + ExternalBlocking.trackingParameterFilters()
            filters += ["! Remove tracking from links: tracking redirectors (Brave's debounce rules)"] + ExternalBlocking.debounceFilters()
        }
        // Ad blocking off with link tracking on: only the user filters (the tracking rules) stay.
        let off = !ads && !prefs.stripTrackingParameters
        return [
            "stock": stock,
            "imports": imports,
            "whitelist": ContentBlocker.shared.disabledSites(isPrivate: false).sorted(),
            "synced": UserDefaults.standard.stringArray(forKey: Self.syncedKey) ?? [],
            "off": off,
            "keepLists": off,
            "userFilters": filters.joined(separator: "\n") + "\n",
            "autoUpdate": !off,
            "reloadWaitMs": holding ? 4000 : 15000,
        ]
    }

    // MARK: Cookie refusals

    /// Where the cookie list is kept when BlockerKit hasn't downloaded it yet (its bundled data has no raw lists).
    static var cookieListCache: URL {
        EngineStore.userDataDirectory.deletingLastPathComponent().appendingPathComponent("ChromiumBlocker", isDirectory: true)
    }

    /// The refusals of `list`: from BlockerKit's latest download, else Kite's own download (a day at most old).
    private func cookieRefusals(for list: ExternalBlocking.FilterList) -> [String] {
        if let text = ExternalBlocking.downloadedList(list.id) { return ExternalBlocking.cookieRefusals(fromList: text) }
        let file = Self.cookieListCache.appendingPathComponent("\(list.id).txt")
        let text = try? String(contentsOf: file, encoding: .utf8)
        let age = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { -$0.timeIntervalSinceNow }
        if text == nil || (age ?? .infinity) > 86_400 { downloadCookieList(list, to: file) }
        return text.map(ExternalBlocking.cookieRefusals(fromList:)) ?? []
    }

    private func downloadCookieList(_ list: ExternalBlocking.FilterList, to file: URL) {
        guard cookieDownload == nil, list.url.scheme == "https" else { return }
        let url = list.url
        cookieDownload = Task.detached(priority: .utility) {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            var saved = false
            if let (data, response) = try? await session.data(from: url), (response as? HTTPURLResponse)?.statusCode == 200,
               data.count > 1_000, data.count < 8_000_000, response.url?.scheme == "https" {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                saved = (try? data.write(to: file, options: .atomic)) != nil
            }
            let didSave = saved
            await MainActor.run {
                let blocker = ChromiumBlocker.shared
                blocker.cookieDownload = nil
                if didSave { blocker.scheduleApply() }
            }
        }
    }

    // MARK: uBlock Origin's page

    struct CallError: Error { let message: String }

    /// Runs `expression` in uBlock Origin's page and returns its value. Retries once on a page that went away.
    func call(_ expression: String, extensionId id: String, timeout: TimeInterval) async -> Result<Any?, CallError> {
        let end = Date().addingTimeInterval(timeout)
        var attempt = 0
        while true {
            attempt += 1
            let remaining = end.timeIntervalSinceNow
            guard remaining > 0.5 else { return .failure(CallError(message: "the call timed out")) }
            guard let tab = await blockerPage(extensionId: id, until: end) else {
                if attempt < 3 { try? await Task.sleep(for: .milliseconds(300)); continue }
                return .failure(CallError(message: "uBlock Origin's page didn't open"))
            }
            let left = max(500, Int(end.timeIntervalSinceNow * 1000) - 300)
            let script = ChromiumBlockerScript.script(expression, extensionId: id, milliseconds: left)
            let json = await evaluate(script, in: tab, timeout: TimeInterval(left) / 1000 + 2)
            keepPageOpen()
            guard let json, let data = json.data(using: .utf8),
                  let answer = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? [String: Any] else {
                closePage()
                if attempt < 3 { continue }
                return .failure(CallError(message: "no answer"))
            }
            if let error = answer["error"] as? String {
                let retriable = ["no reply", "no answer", "context invalidated", "not the extension page", "closed"]
                    .contains { error.contains($0) }
                if retriable, attempt < 3 { closePage(); continue }
                return .failure(CallError(message: error))
            }
            let value = answer["value"]
            return .success(value is NSNull ? nil : value)
        }
    }

    /// The read the self-test and diagnostics use.
    func state() async -> [String: Any]? {
        guard let id = extensionId else { return nil }
        if case .success(let value) = await call("kite.state()", extensionId: id, timeout: 15) { return value as? [String: Any] }
        return nil
    }

    private func blockerPage(extensionId id: String, until end: Date) async -> ACTab? {
        let origin = "chrome-extension://\(id)/"
        if let page, page.closed != true, page.url?.hasPrefix(origin) == true { return page }
        closePage()
        guard let tab = ChromiumRuntime.shared.openHiddenTab(origin + ChromiumBlockerScript.pageFile) else { return nil }
        ArdiaCore.set(tab, "muted", true)
        page = tab
        while Date() < end {
            if tab.closed == true { break }
            if tab.loading != true, tab.url?.hasPrefix(origin) == true { return tab }
            try? await Task.sleep(for: .milliseconds(30))
        }
        closePage()
        return nil
    }

    /// The page closes after 30 s without calls (it costs a renderer).
    private func keepPageOpen() {
        pageIdle?.cancel()
        pageIdle = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self, !self.applying else { return }
            self.closePage()
        }
    }

    private func closePage() {
        pageIdle?.cancel()
        pageIdle = nil
        page?.close?()
        page = nil
    }

    private func evaluate(_ code: String, in tab: ACTab, timeout: TimeInterval) async -> String? {
        guard tab.evaluate != nil else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let once = Once(continuation)
            tab.evaluate?(code) { json in
                DispatchQueue.main.async { MainActor.assumeIsolated { once.finish(json) } }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { MainActor.assumeIsolated { once.finish(nil) } }
        }
    }

    @MainActor private final class Once {
        private var continuation: CheckedContinuation<String?, Never>?
        init(_ continuation: CheckedContinuation<String?, Never>) { self.continuation = continuation }
        func finish(_ value: String?) { continuation?.resume(returning: value); continuation = nil }
    }
}
