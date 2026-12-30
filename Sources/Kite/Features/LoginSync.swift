import AppKit
import CloudKit
import CryptoKit
import LoginSyncKit
import WebKit
import os

/// Login sync with iCloud (docs/login-sync.md): this profile's sign-ins (cookies) and site
/// storage stay the same on every Mac and iPhone with Kite on the same Apple Account,
/// end-to-end encrypted in the user's private CloudKit database. `LoginSyncKit` does the
/// syncing; this file connects it to Kite: when it runs, what it may see, the page script
/// that reports a page's localStorage, navigations, reloads, Settings.
///
/// Never synced: private windows (their stores aren't the profile's), Kite's own pages,
/// AI agents' tabs and headless runs, test and benchmark runs (`-KiteDataDir`, `-KiteBackground`,
/// benches), sites on the "don't sync" list, localhost and IP addresses.
@MainActor
final class LoginSync: NSObject, WKScriptMessageHandler, PageMessageReceiver {
    static let shared = LoginSync()
    static let prefKey = "loginSync"
    static let handlerName = "kiteLoginSync"
    private static let logger = Logger(subsystem: "com.arturberkovics.kite", category: "LoginSync")

    private(set) var engine: LoginSyncEngine?
    private var store: WebKitLocalStore?
    private var lastActivationFetch = Date.distantPast
    private var lastNavigationFetch = Date.distantPast
    private var installed = NSHashTable<WKUserContentController>.weakObjects()
    private var visits = NSMapTable<Tab, Visit>.weakToStrongObjects()

    let signIns = SignInWatcher()

    private final class Visit {
        let site: String
        let time: Date
        var reloaded: Bool
        init(site: String, time: Date, reloaded: Bool) { self.site = site; self.time = time; self.reloaded = reloaded }
    }

    // MARK: Where it runs

    #if DEBUG
    /// Tests: a shared folder instead of CloudKit (`-KiteLoginSyncFolder <dir>`), or a CloudKit
    /// zone of their own (`-KiteLoginSyncZone <name>`, a build signed with KITE_ICLOUD=dev).
    static let testFolder = LaunchArguments.string("KiteLoginSyncFolder")
    static let testZone = LaunchArguments.string("KiteLoginSyncZone")
    static var isTestRun: Bool { testFolder != nil || testZone != nil }
    #else
    static let isTestRun = false
    #endif

    /// This copy of Kite can reach iCloud (signed with the iCloud entitlement), or a test transport is set.
    var isSupported: Bool { Self.isTestRun || CloudKitTransport.isEntitled() }

    /// A process that may sync: the user's own Kite (no test or benchmark run, no headless agent run).
    var isEligibleProcess: Bool {
        if Bench.enabled { return false }
        if Self.isTestRun { return true }
        return !AppPaths.isOverridden && !AppDelegate.isTestBackground
    }

    /// The setting (on by default where it can work).
    var enabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.prefKey) == nil { return isSupported && isEligibleProcess && !Self.isTestRun }
            return UserDefaults.standard.bool(forKey: Self.prefKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.prefKey)
            // Turned on by the user: with the iCloud account signed in now.
            if newValue, isEligibleProcess, isSupported { (makeEngine().transport as? CloudKitTransport)?.adoptCurrentAccount() }
            applyEnabled()
        }
    }

    /// Whether new tabs get the storage script (decided before the engine starts, so restored tabs have it).
    private var wantsPageScript: Bool { enabled && isSupported && isEligibleProcess }

    /// One zone per profile: the default profile's, or one named after the profile (the same
    /// name on two Macs syncs the same logins).
    static var zoneName: String {
        #if DEBUG
        if let testZone { return testZone }
        #endif
        guard let id = ProfileContext.id else { return "Logins" }
        let name = Profiles.registry().profiles.first { $0.id == id }?.syncKey ?? id.uuidString
        let digest = SHA256Hex.of(name).prefix(16)
        return "Logins-\(digest)"
    }

    private var folder: URL { AppPaths.support.appendingPathComponent("LoginSync", isDirectory: true) }

    // MARK: Lifecycle

    /// LaunchWarmup, once this process holds the profile's lock: the state files `didFinishLaunching`
    /// needs are read on another core meanwhile.
    func preloadState() {
        guard isEligibleProcess, isSupported, enabled, !AgentHeadless.isHidden else { return }
        SyncStatePreload.start(logins: folder.appendingPathComponent(Self.zoneName),
                               passwords: PasswordSync.shared.isDefaultProfile && PasswordSync.shared.isOn ? folder.appendingPathComponent(PasswordSync.zoneName) : nil)
    }

    /// Features.didFinishLaunching (after the first window, off the first-paint path).
    func didFinishLaunching() {
        defer { SyncStatePreload.end() }
        guard isEligibleProcess else { return }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { LoginSync.shared.appDidBecomeActive() }
        }
        applyEnabled()
        PasswordSync.shared.didFinishLaunching()   // saved passwords (Passwords/PasswordSync.swift)
    }

    private func applyEnabled() {
        guard isEligibleProcess, isSupported else { return }
        if enabled {
            // Headless (an agent started Kite): nothing syncs until the user opens Kite.
            guard !AgentHeadless.isHidden else { return }
            start()
        } else {
            engine?.stop()
        }
        PasswordSync.shared.apply()
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    static let didChange = Notification.Name("KiteLoginSyncDidChange")

    private func makeEngine() -> LoginSyncEngine {
        if let engine { return engine }
        let zone = Self.zoneName
        let transport: LoginSyncTransport
        #if DEBUG
        if let testFolder = Self.testFolder {
            transport = FolderTransport(folder: URL(fileURLWithPath: (testFolder as NSString).expandingTildeInPath, isDirectory: true), secret: zone)
        } else {
            transport = CloudKitTransport(zoneName: zone, stateURL: folder.appendingPathComponent(zone + ".cloudkit"))
        }
        #else
        transport = CloudKitTransport(zoneName: zone, stateURL: folder.appendingPathComponent(zone + ".cloudkit"))
        #endif
        let store = WebKitLocalStore(dataStore: Profiles.dataStore)
        self.store = store
        var options = LoginSyncEngine.Options(siteOf: { SiteOrigin.registrable($0) })
        #if DEBUG
        options.allowLocalHosts = LaunchArguments.bool("KiteLoginSyncAllowLocal")
        if let window = LaunchArguments.string("KiteLoginSyncRejectWindow").flatMap(Double.init) { options.rejectionWindow = window }
        if Self.isTestRun { options.observeDelay = 0.3; options.sendDelay = 0.4 }
        #endif
        // While Chromium runs, site storage also comes from and goes to its profile (cookies: EngineLoginMigration).
        let local: LoginSyncLocalStore = EngineMode.running == .webkit ? store : EngineAwareLocalStore(webKit: store)
        let engine = LoginSyncEngine(transport: transport, local: local, stateURL: folder.appendingPathComponent(zone + ".state"), options: options)
        engine.onApplied = { [weak self] site, signedIn in self?.applied(site: site, signedIn: signedIn) }
        engine.onStatusChange = { _ in NotificationCenter.default.post(name: Self.didChange, object: nil) }
        engine.onRejected = { site in Self.logger.notice("\(site, privacy: .private) asked to sign in again on this Mac: not synced here") }
        engine.onRemoteRemoved = { [weak self] in
            // Removed from iCloud on another device: off here too, until the user turns it on.
            UserDefaults.standard.set(false, forKey: Self.prefKey)
            self?.store?.stopObserving()
            NotificationCenter.default.post(name: Self.didChange, object: nil)
        }
        let log: (String) -> Void = { message in
            Self.logger.info("\(message, privacy: .private)")
            if Self.isTestRun { print("  log A: \(message)"); fflush(stdout) }
        }
        engine.log = log
        (transport as? CloudKitTransport)?.log = log
        self.engine = engine
        signIns.engine = engine
        return engine
    }

    private func start() {
        let engine = makeEngine()
        guard !engine.isRunning else { return }
        store?.startObserving()
        addScriptToOpenTabs()
        if engine.transport is CloudKitTransport, !Self.isTestRun || !AppDelegate.isBackground {
            NSApp.registerForRemoteNotifications()   // CloudKit's pushes: other devices' changes arrive in seconds
        }
        Task { await engine.start() }
    }

    /// Kite quits: what sync recorded is on the disk when this returns.
    func flushToDisk() { engine?.flushToDisk() }

    private func appDidBecomeActive() {
        guard enabled, isSupported else { return }
        PasswordSync.shared.appDidBecomeActive()
        if engine?.isRunning != true { applyEnabled(); return }
        guard Date().timeIntervalSince(lastActivationFetch) > 10 else { return }
        lastActivationFetch = Date()
        Task { await engine?.fetch() }
    }

    /// AppDelegate: a CloudKit push (another device changed something). A zone's push fetches
    /// only that zone's engine; a push that names no zone fetches both.
    func didReceiveRemoteNotification(_ userInfo: [String: Any]) {
        guard let note = CKNotification(fromRemoteNotificationDictionary: userInfo) else { return }
        let zone = (note as? CKRecordZoneNotification)?.recordZoneID?.zoneName
        if zone == nil || zone == PasswordSync.zoneName { PasswordSync.shared.didReceiveRemoteNotification() }
        guard zone == nil || zone == Self.zoneName, let engine, engine.isRunning else { return }
        Task { await engine.fetch() }
    }

    // MARK: Pages

    /// WebEngine.configureFresh: every normal tab's content controller gets the script that
    /// reports its page's localStorage (main frame, Kite's isolated world). Never private windows.
    func install(on controller: WKUserContentController, isPrivate: Bool) {
        guard !isPrivate, wantsPageScript, !installed.contains(controller) else { return }
        installed.add(controller)
        controller.addUserScript(Self.script)
        controller.add(self, contentWorld: FeatureWorld.world, name: Self.handlerName)
    }

    private func addScriptToOpenTabs() {
        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] where !controller.model.isPrivate {
            for tab in controller.model.allTabs {
                guard let webView = tab.webView, webView.configuration.websiteDataStore === Profiles.dataStore else { continue }
                install(on: webView.configuration.userContentController, isPrivate: false)
            }
        }
    }

    private static let script = WKUserScript(source: PageStorageReport.source(handlerName: handlerName), injectionTime: .atDocumentEnd,
                                             forMainFrameOnly: true, in: FeatureWorld.world)

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.world == FeatureWorld.world else { return }
        storageReported(PageMessage(message))
    }

    /// A Chromium tab's report (its isolated world's; the page's own world never reaches this handler).
    func receive(_ message: PageMessage) async throws -> Any? {
        storageReported(message)
        return nil
    }

    private func storageReported(_ message: PageMessage) {
        guard message.isMainFrame, let origin = message.origin,
              let webView = message.webView, webView.configuration.websiteDataStore === Profiles.dataStore,
              !((webView as? ChromiumWebView)?.isPrivatePage ?? false), !isAgent(webView),
              let report = PageStorageReport(isMainFrame: true, scheme: origin.scheme, host: origin.host, port: origin.port,
                                             body: message.body) else { return }
        #if DEBUG
        Self.reportsForTesting += 1
        #endif
        guard let engine, engine.isRunning else { return }
        engine.observeStorage(origin: report.origin, items: report.items, firstInDocument: report.isFirst)
    }

    #if DEBUG
    /// Storage reports taken (ChromiumLoginSelfTest).
    static var reportsForTesting = 0
    #endif

    private func isAgent(_ webView: WKWebView) -> Bool {
        if AgentHooks.isDriving(webView) { return true }
        guard let tab = Features.tab(for: webView) else { return AgentHeadless.isHidden }
        return isAgent(tab)
    }

    private func isAgent(_ tab: Tab) -> Bool {
        if tab.agentClient != nil { return true }
        if let webView = tab.webView, AgentHooks.isDriving(webView) { return true }
        return tab.owner.map(AgentHeadless.isAgentModel) ?? false
    }

    // MARK: Navigation

    /// TabWebDelegate, a main-frame navigation about to start: when another device's changes
    /// for that site are being applied right now, it waits for them (at most 1.5 s), so the
    /// page loads signed in. Also asks iCloud for news now and then (pushes are the main path).
    func beforeNavigation(to url: URL?, in webView: WKWebView, proceed: @escaping @MainActor () -> Void) {
        guard let engine, engine.isRunning, let url, let host = url.host?.lowercased(),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              webView.configuration.websiteDataStore === Profiles.dataStore else { proceed(); return }
        let site = SiteOrigin.registrable(host)
        // An agent's page: whatever the site sets now is the agent's, never synced.
        if isAgent(webView) { engine.absorbChanges(site: site); proceed(); return }
        engine.endAbsorbing(site: site)
        signIns.willLoad(url, in: webView, site: site)
        if Date().timeIntervalSince(lastNavigationFetch) > 5, engine.isSynced(site: site) {
            lastNavigationFetch = Date()
            Task { await engine.fetch(blocking: false) }
        }
        guard engine.isSettling(site: site) else { proceed(); return }
        Task {
            await engine.waitUntilSettled(timeout: 1.5)
            proceed()
        }
    }

    /// Features.didCommit: remembers when each tab arrived on a site (to reload it once if that
    /// site's sign-in arrives shortly after); an agent's tab marks the site's cookie changes as
    /// the agent's, which never sync.
    func didCommit(_ webView: WKWebView, tab: Tab) {
        guard let engine, engine.isRunning, !tab.isPrivate, let url = webView.url, let host = url.host?.lowercased(),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return }
        let site = SiteOrigin.registrable(host)
        if isAgent(tab) {
            engine.absorbChanges(site: site)
            return
        }
        engine.siteUsed(site)
        signIns.pageChanged(in: webView)
        let previous = visits.object(forKey: tab)
        let carried = previous.map { $0.site == site && $0.reloaded && Date().timeIntervalSince($0.time) < 120 } ?? false
        visits.setObject(Visit(site: site, time: carried ? previous!.time : Date(), reloaded: carried), forKey: tab)
    }

    /// Another device's sign-in for `site` was applied: a tab that opened the site in the last two
    /// minutes (and probably shows its sign-in page) reloads, once.
    private func applied(site: String, signedIn: Bool) {
        guard signedIn else { return }
        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] where !controller.model.isPrivate {
            for tab in controller.model.allTabs {
                guard let visit = visits.object(forKey: tab), visit.site == site, !visit.reloaded,
                      Date().timeIntervalSince(visit.time) < 120, tab.webView != nil, !isAgent(tab) else { continue }
                visit.reloaded = true
                Self.logger.info("reloading a tab of \(site, privacy: .private): its sign-in arrived from another device")
                guard let webView = tab.webView else { continue }
                // A Chromium tab reloads once the sign-in is in its engine's cookie jar too (EngineLoginMigration).
                SignInWatcher.reloadIfUntouched(webView) { [weak tab, weak webView] in
                    guard webView?.isChromium == true else { tab?.reload(); return }
                    Task { @MainActor in
                        await EngineLoginMigration.shared.pushToEngine()
                        tab?.reload()
                    }
                }
            }
        }
    }

    /// PasswordManager: a password form was submitted, or a visible one is on the page (the user's tabs).
    func passwordSubmitted(in webView: WKWebView, host: String) {
        guard isSyncedPage(webView) else { return }
        signIns.passwordSubmitted(in: webView, site: SiteOrigin.registrable(host))
    }

    func signInFormShown(in webView: WKWebView, host: String) {
        guard isSyncedPage(webView) else { return }
        signIns.formShown(in: webView, site: SiteOrigin.registrable(host))
    }

    private func isSyncedPage(_ webView: WKWebView) -> Bool {
        engine?.isRunning == true && webView.configuration.websiteDataStore === Profiles.dataStore && !isAgent(webView)
    }

    // MARK: Clearing data here

    /// Delete browsing data, Remove site data, a site's Delete cookies: stays on this Mac.
    /// `sites` nil: every site.
    func willClearLocally(sites: Set<String>?) {
        engine?.beginLocalClear(sites: sites)
        EngineLoginMigration.shared.changedOnPurpose(sites: sites, follow: true)   // Chromium's copies go too
    }

    /// An AI agent's cookie or site-data tools change `host`'s site: never synced.
    func agentWillChange(host: String) {
        let site = SiteOrigin.registrable(host.lowercased())
        engine?.absorbChanges(site: site)
        EngineLoginMigration.shared.changedOnPurpose(sites: [site], in: [.webkit, .chromium])
    }

    // MARK: Settings

    var statusText: String {
        if !isEligibleProcess { return "Not available in test runs" }
        if !isSupported { return "Needs a copy of Kite signed for iCloud" }
        if let engine, engine.wasRemovedRemotely || engine.status == .removedRemotely { return LoginSyncStatus.removedRemotely.text() }
        guard enabled else { return "Off" }
        if AgentHeadless.isHidden { return "Starts when you open Kite" }
        return (engine?.status ?? .starting).text()
    }

    func settingsJSON() -> [String: Any] {
        let engine = isEligibleProcess && isSupported ? makeEngine() : nil
        var out: [String: Any] = [
            "enabled": enabled,
            "supported": isSupported && isEligibleProcess,
            "status": statusText,
            "excluded": engine?.excludedSites ?? [],
            "rejected": engine?.rejectedSites ?? [],
            "profile": Profiles.currentName,
            "passwords": PasswordSync.shared.settingsJSON(),
        ]
        if let date = engine?.lastSync { out["lastSync"] = date.timeIntervalSince1970 * 1000 }
        return out
    }

    /// `loginSync.*` commands of kite://settings.
    func handle(_ command: String, _ args: [String: Any], reply: @escaping @MainActor (Any?, String?) -> Void) {
        switch command {
        case "loginSync.get":
            reply(settingsJSON(), nil)
        case "loginSync.passwords", "loginSync.passwords.send":
            PasswordSync.shared.handle(command, args, reply: reply)
        case "loginSync.exclude":
            guard isEligibleProcess, isSupported, let site = Self.site(from: args["site"] as? String ?? "") else {
                reply(["error": "Enter a website, like example.com"], nil); return
            }
            makeEngine().setExcluded(site, args["excluded"] as? Bool ?? true)
            reply(["site": site], nil)
        case "loginSync.retry":
            engine?.retryRejected(args["site"] as? String ?? "")
            reply(true, nil)
        case "loginSync.syncNow":
            guard let engine, engine.isRunning else { reply(false, nil); return }
            Task { await engine.flush(); await engine.fetch(); reply(true, nil) }
        case "loginSync.removeRemote":
            guard isEligibleProcess, isSupported else { reply(["error": "Login sync isn't available in this copy of Kite."], nil); return }
            let engine = makeEngine()
            Task {
                do {
                    try await engine.removeRemoteData()
                    UserDefaults.standard.set(false, forKey: Self.prefKey)
                    self.store?.stopObserving()
                    // The passwords' zone too (the keychain keeps every login).
                    try await PasswordSync.shared.removeRemoteData()
                    NotificationCenter.default.post(name: Self.didChange, object: nil)
                    reply(true, nil)
                } catch {
                    reply(["error": "iCloud couldn't remove the data: \(error.localizedDescription)"], nil)
                }
            }
        default:
            reply(nil, "unknown command")
        }
    }

    /// "Mail.Google.com", "https://www.example.co.uk/x" → registrable domain.
    static func site(from text: String) -> String? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !text.contains("://") { text = "https://" + text }
        guard let host = URL(string: text)?.host, host.contains("."), !host.hasPrefix("."), !host.hasSuffix(".") else { return nil }
        return SiteOrigin.registrable(host)
    }
}

/// Hex SHA-256 (zone names; never of secrets).
enum SHA256Hex {
    static func of(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
