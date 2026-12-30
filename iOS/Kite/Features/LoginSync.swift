import CloudKit
import LoginSyncKit
import UIKit
import WebKit

/// Login sync with iCloud (docs/login-sync.md): the same engine as the Mac app
/// (`LoginSyncKit`), on the default profile's zone ("Logins"). Private tabs never sync: their
/// store isn't the one observed and they don't get the page script.
@MainActor
final class LoginSync: NSObject, WKScriptMessageHandler {
    static let shared = LoginSync()
    static let prefKey = "loginSync"
    private static let handlerName = "kiteLoginSync"

    private(set) var engine: LoginSyncEngine?
    private var store: WebKitLocalStore?
    private let installed = NSHashTable<WKUserContentController>.weakObjects()
    private let visits = NSMapTable<Tab, Visit>.weakToStrongObjects()
    let signIns = SignInWatcher()
    private var lastFetch = Date.distantPast

    private final class Visit {
        let site: String
        let time: Date
        var reloaded: Bool
        init(site: String, time: Date, reloaded: Bool) { self.site = site; self.time = time; self.reloaded = reloaded }
    }

    /// Built with the iCloud entitlement (`scripts/ios-build.sh device` with KITE_TEAM sets it).
    /// CloudKit traps in an app without it, so nothing here touches CloudKit then.
    var isSupported: Bool { (Bundle.main.object(forInfoDictionaryKey: "KiteLoginSync") as? String) == "YES" && !Bench.enabled }

    var enabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.prefKey) == nil ? isSupported : UserDefaults.standard.bool(forKey: Self.prefKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.prefKey)
            if newValue, isSupported { (makeEngine().transport as? CloudKitTransport)?.adoptCurrentAccount() }
            if newValue { start() } else { engine?.stop(); store?.stopObserving() }
            PasswordSync.shared.apply()   // passwords sync while login sync is on (Passwords/PasswordSync.swift)
        }
    }

    // MARK: Lifecycle

    /// FeatureList: hooks only; the engine starts after the first page is on screen.
    static func install() {
        registerSettings()
        guard shared.isSupported else { return }
        PageScripts.register { shared.installScript(on: $0, isPrivate: $1) }
        WebHooks.shared.didCommit.append { shared.didCommit($0) }
        AppLifecycle.shared.onWillEnterForeground { shared.fetch() }
        AppLifecycle.shared.onDidEnterBackground { shared.leaveForeground() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MainActor.assumeIsolated { shared.start() } }
        PasswordSync.install()   // saved passwords (Passwords/PasswordSync.swift)
    }

    private func makeEngine() -> LoginSyncEngine {
        if let engine { return engine }
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LoginSync", isDirectory: true)
        let store = WebKitLocalStore(dataStore: .default())
        self.store = store
        let engine = LoginSyncEngine(transport: CloudKitTransport(zoneName: "Logins", stateURL: folder.appendingPathComponent("Logins.cloudkit")),
                                     local: store, stateURL: folder.appendingPathComponent("Logins.state"),
                                     options: .init(siteOf: { SiteOrigin.registrable($0) }))
        engine.onStatusChange = { _ in Self.changed() }
        engine.onRejected = { _ in Self.changed() }
        engine.onApplied = { [weak self] site, signedIn in if signedIn { self?.reloadTabs(of: site) } }
        engine.onRemoteRemoved = { [weak self] in
            UserDefaults.standard.set(false, forKey: Self.prefKey)
            self?.store?.stopObserving()
            Self.changed()
        }
        self.engine = engine
        signIns.engine = engine
        return engine
    }

    private func start() {
        guard isSupported, enabled else { return }
        let engine = makeEngine()
        guard !engine.isRunning else { return }
        store?.startObserving()
        UIApplication.shared.registerForRemoteNotifications()   // CloudKit's pushes; nothing is shown to the user
        Task { await engine.start() }
    }

    private func fetch(every seconds: TimeInterval = 10, blocking: Bool = true) {
        guard let engine, engine.isRunning, Date().timeIntervalSince(lastFetch) > seconds else { return }
        lastFetch = Date()
        Task { await engine.fetch(blocking: blocking) }
    }

    /// AppDelegate: a CloudKit push (another device changed something). A zone's push fetches
    /// only that zone's engine; one that names no zone fetches both, at the same time.
    static func didReceiveRemoteNotification(_ userInfo: [AnyHashable: Any]) async {
        guard let note = CKNotification(fromRemoteNotificationDictionary: userInfo) else { return }
        let zone = (note as? CKRecordZoneNotification)?.recordZoneID?.zoneName
        let forPasswords = zone == nil || zone == PasswordSync.zoneName, forLogins = zone == nil || zone == "Logins"
        async let passwords: Void = forPasswords ? PasswordSync.didReceiveRemoteNotification() : ()
        if forLogins, let engine = shared.engine, engine.isRunning { await engine.fetch() }
        await passwords
    }

    /// What changed goes out before iOS suspends the app.
    private func leaveForeground() {
        guard let engine, engine.isRunning else { return }
        var task = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        task = UIApplication.shared.beginBackgroundTask(expirationHandler: end)
        Task {
            await engine.flush()
            engine.persistNow()
            end()
        }
    }

    // MARK: Pages

    private func installScript(on controller: WKUserContentController, isPrivate: Bool) {
        guard !isPrivate, enabled, !installed.contains(controller) else { return }
        installed.add(controller)
        controller.addUserScript(WKUserScript(source: PageStorageReport.source(handlerName: Self.handlerName), injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: PasswordManager.world))
        controller.add(self, contentWorld: PasswordManager.world, name: Self.handlerName)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let engine, engine.isRunning, message.webView?.configuration.websiteDataStore.isPersistent == true,
              let report = PageStorageReport(message) else { return }
        engine.observeStorage(origin: report.origin, items: report.items, firstInDocument: report.isFirst)
    }

    private static func site(of url: URL?) -> String? {
        guard let url, let host = url.host, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return SiteOrigin.registrable(host)
    }

    /// TabWebDelegate, a main-frame load about to start: it waits (at most 1.5 s) while another
    /// device's sign-in for the site is being applied.
    static func beforeNavigation(to url: URL, in webView: WKWebView, isPrivate: Bool, proceed: @escaping @MainActor () -> Void) {
        guard let engine = shared.engine, engine.isRunning, !isPrivate, let site = site(of: url) else { proceed(); return }
        shared.signIns.willLoad(url, in: webView, site: site)
        if engine.isSynced(site: site) { shared.fetch(every: 5, blocking: false) }
        guard engine.isSettling(site: site) else {
            proceed()
            return
        }
        Task {
            await engine.waitUntilSettled(timeout: 1.5)
            proceed()
        }
    }

    private func didCommit(_ tab: Tab) {
        guard let engine, engine.isRunning, !tab.isPrivate, let webView = tab.webView, let site = Self.site(of: webView.url) else { return }
        engine.siteUsed(site)
        signIns.pageChanged(in: webView)
        let old = visits.object(forKey: tab)
        let again = old.map { $0.site == site && $0.reloaded && Date().timeIntervalSince($0.time) < 120 } ?? false
        visits.setObject(Visit(site: site, time: again ? old!.time : Date(), reloaded: again), forKey: tab)
    }

    /// A tab that opened the site in the last two minutes reloads, once, when its sign-in arrives.
    private func reloadTabs(of site: String) {
        for tab in TabLifecycle.shared.allStores.flatMap(\.allTabs) {
            guard let visit = visits.object(forKey: tab), visit.site == site, !visit.reloaded, let webView = tab.webView,
                  Date().timeIntervalSince(visit.time) < 120 else { continue }
            visit.reloaded = true
            SignInWatcher.reloadIfUntouched(webView) { [weak tab] in tab?.reload() }
        }
    }

    /// Clear History and Website Data: stays on this device.
    static func willClearLocally() { shared.engine?.beginLocalClear(sites: nil) }

    /// PasswordManager: a password was submitted, or a sign-in form is on the page.
    static func password(_ event: String, in webView: WKWebView, host: String) {
        guard shared.engine?.isRunning == true, webView.configuration.websiteDataStore.isPersistent else { return }
        let site = SiteOrigin.registrable(host)
        switch event {
        case "submit": shared.signIns.passwordSubmitted(in: webView, site: site)
        case "form": shared.signIns.formShown(in: webView, site: site)
        default: shared.signIns.pageChanged(in: webView)
        }
    }

    // MARK: Settings

    /// What Settings shows about sync.
    struct SettingsState {
        var supported: Bool
        var enabled: Bool
        /// nil while the engine isn't running.
        var status: LoginSyncStatus?
        var removedRemotely = false
        var excluded: [String] = []
        var rejected: [String] = []

        var running: Bool { status != nil && status != .off }

        /// The line under the switch (the Mac's wording), nil when there is nothing to say.
        var statusText: String? {
            if !supported { return "Needs a copy of Kite signed for iCloud" }
            if removedRemotely { return LoginSyncStatus.removedRemotely.text() }
            guard enabled else { return nil }
            return (status ?? .starting).text()
        }

        /// The main list's row: On, Off, or Not Syncing when the user must act.
        var shortStatus: String {
            guard supported else { return "Unavailable" }
            guard enabled, !removedRemotely else { return "Off" }
            switch status {
            case .some(let status) where status.blocksSync: return "Not Syncing"
            case .error: return "Not Syncing"
            default: return "On"
            }
        }
    }

    var settingsState: SettingsState {
        #if DEBUG
        if let preview = Self.preview { return preview }
        #endif
        let engine = isSupported ? self.engine : nil
        return SettingsState(supported: isSupported, enabled: enabled, status: engine?.isRunning == true ? engine?.status : nil,
                             removedRemotely: engine?.wasRemovedRemotely ?? false,
                             excluded: engine?.excludedSites ?? [], rejected: engine?.rejectedSites ?? [])
    }

    private nonisolated static func changed() { NotificationCenter.default.post(name: SettingsRegistry.didChange, object: nil) }

    private func setEnabledFromSettings(_ on: Bool) {
        #if DEBUG
        if Self.preview != nil {
            Self.preview?.enabled = on
            Self.preview?.removedRemotely = false
            Self.preview?.status = on ? .synced(Date()) : nil
            Self.changed()
            return
        }
        #endif
        enabled = on
        Self.changed()
    }

    /// Settings ▸ Sync ▸ Sites That Don't Sync (the list itself syncs to every device).
    func setExcluded(_ site: String, _ excluded: Bool) {
        #if DEBUG
        if Self.preview != nil {
            Self.preview?.excluded.removeAll { $0 == site }
            if excluded { Self.preview?.excluded.append(site); Self.preview?.excluded.sort() }
            Self.changed()
            return
        }
        #endif
        engine?.setExcluded(site, excluded)
        Self.changed()
    }

    /// Settings ▸ Sync ▸ Asked to Sign In Again: lets the site sync again on this device.
    func retryRejected(_ site: String) {
        #if DEBUG
        if Self.preview != nil { Self.preview?.rejected.removeAll { $0 == site }; Self.changed(); return }
        #endif
        engine?.retryRejected(site)
        Self.changed()
    }

    private func syncNow() {
        #if DEBUG
        if Self.preview != nil {
            Self.preview?.status = .syncing
            Self.changed()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { Self.preview?.status = .synced(Date()); Self.changed() }
            return
        }
        #endif
        guard let engine, engine.isRunning else { return }
        Task { await engine.flush(); await engine.fetch() }
    }

    private func removeRemoteData(_ done: @escaping @MainActor (String?) -> Void) {
        #if DEBUG
        if Self.preview != nil {
            Self.preview?.enabled = false
            Self.preview?.status = nil
            Self.changed()
            done(nil)
            return
        }
        #endif
        guard isSupported else { done("Login sync isn’t available in this copy of Kite."); return }
        let engine = makeEngine()
        Task {
            do {
                try await engine.removeRemoteData()
                UserDefaults.standard.set(false, forKey: Self.prefKey)
                self.store?.stopObserving()
                // The passwords' zone too, as on the Mac (the keychain keeps every login).
                try await PasswordSync.shared.removeRemoteData()
                Self.changed()
                done(nil)
            } catch {
                done("iCloud couldn’t remove the data: \(error.localizedDescription)")
            }
        }
    }

    /// "Mail.Google.com", "https://www.example.co.uk/x" → registrable domain (nil: not a website).
    static func site(from text: String) -> String? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !text.contains("://") { text = "https://" + text }
        guard let host = URL(string: text)?.host, host.contains("."), !host.hasPrefix("."), !host.hasSuffix(".") else { return nil }
        return SiteOrigin.registrable(host)
    }

    private static func registerSettings() {
        // After AutoFill: it carries sign-ins and saved passwords.
        SettingsRegistry.register(order: SettingsRegistry.Order.sync) {
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .page(title: "iCloud Sync", symbol: "icloud", detail: { shared.settingsState.shortStatus },
                      sections: { pageSections(shared.settingsState) }),
            ])
        }
    }

    /// Settings ▸ iCloud Sync, for a state (the Mac's Sync section, worded for this device).
    static func pageSections(_ state: SettingsState) -> [SettingsRegistry.Section] {
        let toggle = SettingsRegistry.Row.toggle(title: "Sync Logins with iCloud", symbol: nil,
                                                 get: { state.supported && state.enabled && !state.removedRemotely },
                                                 set: { shared.setEnabledFromSettings($0) })
        var main: [SettingsRegistry.Row] = [state.supported ? toggle : .disabled(toggle)]
        if let text = state.statusText { main.append(.info(title: "Status", detail: { text })) }
        // Saved passwords ride on the same sync (Passwords/PasswordSync.swift), with their own switch.
        if state.supported, state.enabled, !state.removedRemotely {
            main.append(.toggle(title: "Passwords", symbol: nil,
                                get: { PasswordSync.shared.enabled }, set: { PasswordSync.shared.enabled = $0 }))
            if PasswordSync.shared.enabled, !PasswordSync.shared.statusText.isEmpty {
                main.append(.info(title: "Passwords Status", detail: { PasswordSync.shared.statusText }))
            }
        }

        var now: [SettingsRegistry.Row] = []
        if state.supported, state.enabled, state.running, !(state.status?.blocksSync ?? false) {
            let row = SettingsRegistry.Row.action(title: "Sync Now", symbol: nil, destructive: false) { _ in shared.syncNow() }
            now.append(state.status == .syncing ? .disabled(row) : row)
        }

        var sites: [SettingsRegistry.Row] = []
        if state.supported, state.enabled {
            sites.append(.link(title: "Sites That Don’t Sync", symbol: nil, detail: { state.excluded.isEmpty ? "None" : "\(state.excluded.count)" },
                               open: { SyncSitesViewController(kind: .excluded) }))
            if !state.rejected.isEmpty {
                sites.append(.link(title: "Asked to Sign In Again", symbol: nil, detail: { "\(state.rejected.count)" },
                                   open: { SyncSitesViewController(kind: .rejected) }))
            }
        }

        let remove: [SettingsRegistry.Row] = state.supported ? [
            .action(title: "Remove Synced Data from iCloud", symbol: nil, destructive: true) { confirmRemove(from: $0) },
        ] : []

        return [
            SettingsRegistry.Section(title: nil,
                footer: "Sign-ins, and saved passwords while Passwords is on, sync end-to-end encrypted through iCloud with Kite on your other devices. Private tabs never sync.",
                rows: main),
            SettingsRegistry.Section(title: nil, footer: nil, rows: now),
            SettingsRegistry.Section(title: nil, footer: nil, rows: sites),
            SettingsRegistry.Section(title: nil,
                footer: "Deletes synced sign-ins and passwords from iCloud and turns sync off on every device. Nothing is removed from this \(GeneralSettings.device).",
                rows: remove),
        ]
    }

    private static func confirmRemove(from controller: UIViewController) {
        let alert = UIAlertController(title: "Remove Synced Data from iCloud?",
                                      message: "Sync turns off on every device. Sites stay signed in and passwords stay saved where they are.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Remove", style: .destructive) { [weak controller] _ in
            shared.removeRemoteData { error in
                guard let error, let controller else { return }
                let failed = UIAlertController(title: "Couldn’t Remove Synced Data", message: error, preferredStyle: .alert)
                failed.addAction(UIAlertAction(title: "OK", style: .default))
                controller.present(failed, animated: true)
            }
        })
        controller.present(alert, animated: true)
    }

    #if DEBUG
    /// Debug builds: `-KiteSyncPreview off|noAccount|notSetUp|synced|syncing|error|rejected|removed|unsupported`
    /// shows Settings ▸ iCloud Sync in that state without iCloud (simulator builds have no
    /// entitlement), for checking the wording and for screenshots. The engine never starts.
    static var preview: SettingsState? = {
        guard let name = UserDefaults.standard.string(forKey: "KiteSyncPreview") else { return nil }
        var state = SettingsState(supported: true, enabled: true, status: .synced(Date().addingTimeInterval(-120)),
                                  excluded: ["bank.example", "intranet.example"])
        switch name {
        case "off": state.enabled = false; state.status = nil
        case "noAccount": state.status = .noAccount
        case "notSetUp": state.status = .error("iCloud isn’t set up for Kite yet (schema not deployed)")
        case "syncing": state.status = .syncing
        case "error": state.status = .error("The network connection was lost.")
        case "rejected": state.rejected = ["google.com", "classroom.example"]
        case "removed": state.enabled = false; state.status = nil; state.removedRemotely = true
        case "unsupported": state = SettingsState(supported: false, enabled: false, status: nil)
        default: break
        }
        return state
    }()
    #endif
}

/// Settings ▸ iCloud Sync ▸ Sites That Don't Sync / Asked to Sign In Again: swipe a site to
/// sync it again; the first list also takes a website by name.
@MainActor
final class SyncSitesViewController: UITableViewController {
    enum Kind { case excluded, rejected }
    private let kind: Kind
    private var sites: [String] = []
    private var observer: NSObjectProtocol?

    init(kind: Kind) {
        self.kind = kind
        super.init(style: .insetGrouped)
        title = kind == .excluded ? "Sites That Don’t Sync" : "Asked to Sign In Again"
        navigationItem.largeTitleDisplayMode = .never
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        tableView.cellLayoutMarginsFollowReadableWidth = true
        sites = current()
        observer = NotificationCenter.default.addObserver(forName: SettingsRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    private func current() -> [String] {
        let state = LoginSync.shared.settingsState
        return kind == .excluded ? state.excluded : state.rejected
    }

    /// A site added or removed elsewhere (another device's list arrived) animates in or out.
    private func reload() {
        let new = current()
        guard new != sites else { return }
        let old = sites
        sites = new
        let removed = old.enumerated().filter { !new.contains($0.element) }.map { IndexPath(row: $0.offset, section: 0) }
        let inserted = new.enumerated().filter { !old.contains($0.element) }.map { IndexPath(row: $0.offset, section: 0) }
        tableView.performBatchUpdates {
            tableView.deleteRows(at: removed, with: .fade)
            tableView.insertRows(at: inserted, with: .fade)
        }
        // The footer says something else for an empty list.
        if old.isEmpty != new.isEmpty { tableView.reloadSections([0], with: .fade) }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { kind == .excluded ? 2 : 1 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? sites.count : 1
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        guard section == 0 else { return nil }
        let device = GeneralSettings.device
        switch kind {
        case .excluded:
            return sites.isEmpty ? "Every site syncs. Sites you add here stay on each device, on all your devices."
                : "These sites stay on each device, on all your devices. Swipe to sync one again."
        case .rejected:
            return "These sites signed this \(device) out right after a sign-in from another device arrived, so they aren’t synced here. Sign in here to use them, or swipe to try again."
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        var content = UIListContentConfiguration.cell()
        if indexPath.section == 0 {
            content.text = sites[indexPath.row]
            cell.selectionStyle = .none
            cell.accessibilityTraits = .none
        } else {
            content.text = "Add Website…"
            content.textProperties.color = Design.accent
            content.image = UIImage(systemName: "plus.circle.fill")
            content.imageProperties.tintColor = Design.accent
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool { indexPath.section == 0 }

    override func tableView(_ tableView: UITableView, titleForDeleteConfirmationButtonForRowAt indexPath: IndexPath) -> String? {
        kind == .excluded ? "Sync" : "Try Again"
    }

    override func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        guard editingStyle == .delete, sites.indices.contains(indexPath.row) else { return }
        let site = sites[indexPath.row]
        if kind == .excluded { LoginSync.shared.setExcluded(site, false) } else { LoginSync.shared.retryRejected(site) }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 1 else { return }
        let alert = UIAlertController(title: "Don’t Sync a Website", message: "It and its subdomains stay on each device, e.g. example.com.",
                                      preferredStyle: .alert)
        alert.addTextField {
            $0.placeholder = "example.com"
            $0.keyboardType = .URL
            $0.autocapitalizationType = .none
            $0.autocorrectionType = .no
            $0.returnKeyType = .done
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Add", style: .default) { [weak alert] _ in
            guard let site = LoginSync.site(from: alert?.textFields?.first?.text ?? "") else { return }
            LoginSync.shared.setExcluded(site, true)
        })
        present(alert, animated: true)
    }
}
