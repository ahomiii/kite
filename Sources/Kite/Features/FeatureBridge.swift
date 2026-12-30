import AppKit
import WebKit

/// kite:// page commands for the features (InternalPages forwards every
/// command here first; returns false for commands it doesn't handle).
@MainActor
enum FeatureBridge {
    typealias Reply = @MainActor (Any?, String?) -> Void

    /// Settings-only commands must come from a genuine kite://settings tab that an agent never drove.
    /// Direct Swift test calls pass `webView: nil` in DEBUG builds; Release builds always require a webView.
    private static func isTrustedSettings(_ webView: WKWebView?) -> Bool {
        guard let webView else {
            #if DEBUG
            return true
            #else
            return false
            #endif
        }
        return Settings.isSettings(webView.url) && !AgentHooks.isControlled(webView)
    }

    /// `webView`: the kite:// page that sent the command (nil only in direct Swift test calls).
    static func handle(_ cmd: String, _ args: [String: Any], controller: BrowserWindowController?, webView: WKWebView?,
                       reply: @escaping Reply) -> Bool {
        let str = { (key: String) in args[key] as? String ?? "" }
        switch cmd {
        // Clear browsing data (Brave's dialog: time range + data types), on this profile's store.
        case "browsingData.clear":
            if let webView {
                let host = webView.url?.host?.lowercased()
                guard (Settings.isSettings(webView.url) || host == "history"), !AgentHooks.isControlled(webView) else {
                    reply(nil, "forbidden"); return true
                }
            } else if !isTrustedSettings(nil) {   // no sending page (it is going away): only direct test calls
                reply(nil, "forbidden"); return true
            }
            clearBrowsingData(args, reply: reply)

        // View source: only from an uncontrolled kite://source tab, and only for its own ?url= target.
        case "source.fetch":
            guard let webView,
                  webView.url?.scheme?.lowercased() == InternalPages.scheme,
                  webView.url?.host?.lowercased() == "source",
                  !AgentHooks.isControlled(webView),
                  let requested = URLComponents(url: webView.url!, resolvingAgainstBaseURL: false)?
                      .queryItems?.first(where: { $0.name == "url" })?.value,
                  let url = URL(string: str("url")),
                  url.absoluteString == requested else { reply(nil, "forbidden"); return true }
            // The source tab's own store: a private window's view-source stays private.
            let store = webView.configuration.websiteDataStore
            SourceFetcher.fetch(url, dataStore: store) { result, error in
                guard let result else { reply(["error": error ?? "Failed"], nil); return }
                reply(["text": result.text, "status": result.status, "mime": result.mime,
                       "url": result.finalURL.absoluteString, "truncated": result.truncated], nil)
            }

        // Import from other browsers
        case "import.sources":
            guard isTrustedSettings(webView) else { reply(nil, "forbidden"); return true }
            DispatchQueue.global(qos: .userInitiated).async {
                let rows = BrowserImport.sources().map(\.json)
                let box = UncheckedBox(rows)
                DispatchQueue.main.async { MainActor.assumeIsolated { reply(box.value, nil) } }
            }
        case "import.run":
            guard isTrustedSettings(webView) else { reply(nil, "forbidden"); return true }
            BrowserImport.run(sourceID: str("id"), bookmarks: args["bookmarks"] as? Bool ?? true,
                              history: args["history"] as? Bool ?? true) { outcome in
                var result: [String: Any] = ["bookmarks": outcome.bookmarks, "history": outcome.history,
                                             "readingList": outcome.readingList]
                if let error = outcome.error { result["error"] = error }
                reply(result, nil)
            }
        case "import.show":
            guard isTrustedSettings(webView) else { reply(nil, "forbidden"); return true }
            // Settings ▸ Import browser data: the import window (Onboarding's import step).
            Onboarding.showImport(browser: args["browser"] as? String)
            reply(true, nil)
        case "import.fullDiskAccess":
            guard isTrustedSettings(webView) else { reply(nil, "forbidden"); return true }
            // Test runs never open System Settings (it would come up on the user's screen).
            if !AppDelegate.isTestBackground { ImportAssistant.openFullDiskAccessSettings() }
            reply(true, nil)

        // Default browser
        case "defaultBrowser.get":
            reply(["isDefault": DefaultBrowser.isDefault, "canSet": DefaultBrowser.canSet], nil)
        case "defaultBrowser.set":
            guard isTrustedSettings(webView) else { reply(nil, "forbidden"); return true }
            DefaultBrowser.makeDefault { ok in reply(["isDefault": DefaultBrowser.isDefault, "ok": ok], nil) }

        // Site settings
        case "permissions.list":
            reply(SitePermissions.shared.settingsJSON(), nil)
        case "permissions.set":
            guard isTrustedSettings(webView) else { reply(nil, "forbidden"); return true }
            if let kind = SitePermissions.Kind(rawValue: str("kind")), !str("origin").isEmpty {
                SitePermissions.shared.set(SitePermissions.Decision(rawValue: str("value")), kind, for: str("origin"))
            }
            reply(true, nil)
        case "permissions.clear":
            guard isTrustedSettings(webView) else { reply(nil, "forbidden"); return true }
            if str("origin").isEmpty { SitePermissions.shared.clearAll() } else { SitePermissions.shared.clear(str("origin")) }
            reply(true, nil)

        // Shields (Settings ▸ Shields and ad blocking)
        case "shields.update":
            Task { @MainActor in reply(["message": await WebEngine.shared.blocker.updateLists()], nil) }
        case "shields.disable":
            guard isTrustedSettings(webView) else { reply(nil, "forbidden"); return true }
            // Settings ▸ Shields ▸ add an exception: a host or URL, stored as its site.
            var text = str("site").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !text.contains("://") { text = "https://" + text }
            if let host = URL(string: text)?.host, host.contains("."), !host.hasPrefix("."), !host.hasSuffix(".") {
                WebEngine.shared.blocker.setEnabled(false, for: host)
                NotificationCenter.default.post(name: SiteBlocking.didChange, object: nil)
                reply(["site": BlockerBridge.site(for: host)], nil)
            } else {
                reply(["error": "invalid"], nil)
            }
        case "shields.enable":
            guard isTrustedSettings(webView) else { reply(nil, "forbidden"); return true }
            let site = str("site")
            if WebEngine.shared.blocker.disabledSites.contains(site) {
                WebEngine.shared.blocker.setEnabled(true, for: site)
                NotificationCenter.default.post(name: SiteBlocking.didChange, object: nil)
            }
            reply(true, nil)

        // Cookies and site data (this profile's store)
        case "siteData.list":
            let store = Features.dataStore
            store.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { records in
                MainActor.assumeIsolated { reply(records.map(siteDataRow).sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }, nil) }
            }
        case "siteData.remove":
            guard isTrustedSettings(webView) else { reply(nil, "forbidden"); return true }
            let store = Features.dataStore
            let all = args["all"] as? Bool == true
            let names = Set(args["names"] as? [String] ?? [])
            LoginSync.shared.willClearLocally(sites: all ? nil : names)   // stays on this Mac
            store.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { records in
                MainActor.assumeIsolated {
                    let doomed = records.filter { all || names.contains($0.displayName) }
                    let count = doomed.count
                    store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: doomed) {
                        MainActor.assumeIsolated {
                            let done: @MainActor (Bool) -> Void = { reply($0 ? count : nil, $0 ? nil : "Could not delete the data of Chromium tabs.") }
                            if all { ChromiumData.clear([.siteData, .cache], completion: done) } else { ChromiumData.clear(sites: names.sorted(), completion: done) }
                        }
                    }
                }
            }

        // Login sync (Settings ▸ General ▸ Sync)
        case _ where cmd.hasPrefix("loginSync."):
            guard isTrustedSettings(webView) else { reply(nil, "forbidden"); return true }
            LoginSync.shared.handle(cmd, args, reply: reply)

        // Settings links to native windows
        case "downloads.showFolder":
            NSWorkspace.shared.open(Preferences.shared.resolvedDownloadFolder)
            reply(true, nil)
        case "taskManager.show":
            TaskManager.shared.show()
            reply(true, nil)

        // Profiles
        case "profiles.list":
            reply(Profiles.settingsJSON(), nil)
        case "profiles.add":
            guard isTrustedSettings(webView) else { reply(nil, "forbidden"); return true }
            do {
                let profile = try Profiles.create(name: str("name"))
                if args["open"] as? Bool ?? true { Profiles.open(profile.id) }
                reply(profile.id.uuidString, nil)
            } catch { reply(nil, error.localizedDescription) }
        case "profiles.rename":
            guard isTrustedSettings(webView) else { reply(nil, "forbidden"); return true }
            let id = UUID(uuidString: str("id"))
            guard id != nil || str("id") == "default" else { reply(nil, "Unknown profile."); return true }
            do { try Profiles.rename(id, to: str("name")); reply(true, nil) }
            catch { reply(nil, error.localizedDescription) }
        case "profiles.open":
            guard isTrustedSettings(webView) else { reply(nil, "forbidden"); return true }
            Profiles.open(str("id") == "default" ? nil : UUID(uuidString: str("id")), newWindow: args["newWindow"] as? Bool ?? false)
            reply(true, nil)
        case "profiles.delete":
            guard isTrustedSettings(webView) else { reply(nil, "forbidden"); return true }
            guard let id = UUID(uuidString: str("id")) else { reply(["error": "The default profile can’t be deleted."], nil); return true }
            Profiles.delete(id) { error in
                switch error {
                case .failed?: reply(["error": "Kite couldn’t remove all profile data."], nil)
                case .running?: reply(["error": "Close that profile’s windows first."], nil)
                case .isCurrent?: reply(["error": "You can’t delete the profile you’re using."], nil)
                case .isDefault?: reply(["error": "The default profile can’t be deleted."], nil)
                case nil: reply(true, nil)
                }
            }

        default:
            return false
        }
        return true
    }

    /// One row of Settings ▸ Cookies and site data.
    private static func siteDataRow(_ record: WKWebsiteDataRecord) -> [String: Any] {
        let types = record.dataTypes
        var kinds: [String] = []
        if types.contains(WKWebsiteDataTypeCookies) { kinds.append("Cookies") }
        if !types.isDisjoint(with: [WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage, WKWebsiteDataTypeIndexedDBDatabases,
                                    WKWebsiteDataTypeWebSQLDatabases, WKWebsiteDataTypeFileSystem]) { kinds.append("Storage") }
        if !types.isDisjoint(with: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache,
                                    WKWebsiteDataTypeOfflineWebApplicationCache]) { kinds.append("Cache") }
        if types.contains(WKWebsiteDataTypeServiceWorkerRegistrations) { kinds.append("Service workers") }
        if kinds.isEmpty { kinds.append("Other data") }
        return ["name": record.displayName, "kinds": kinds]
    }

    private static func clearBrowsingData(_ args: [String: Any], reply: @escaping Reply) {
        // Hours back (0 = all time), like Brave's "Time range".
        let rawHours = (args["hours"] as? NSNumber)?.doubleValue ?? 0
        let hours = rawHours.isFinite ? Int(min(max(rawHours, 0), 1_000_000)) : 0
        let since = hours > 0 ? Date(timeIntervalSinceNow: -Double(hours) * 3600) : .distantPast
        var types = Set<String>()
        if args["cookies"] as? Bool == true {
            types.formUnion([WKWebsiteDataTypeCookies, WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage,
                             WKWebsiteDataTypeIndexedDBDatabases, WKWebsiteDataTypeWebSQLDatabases,
                             WKWebsiteDataTypeServiceWorkerRegistrations, WKWebsiteDataTypeFileSystem,
                             // macOS 14 names; the same strings in Ventura's WebKit (Safari 17+).
                             "WKWebsiteDataTypeHashSalt", "WKWebsiteDataTypeMediaKeys", "WKWebsiteDataTypeSearchFieldRecentSearches"])
        }
        if args["cache"] as? Bool == true {
            types.formUnion([WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache,
                             WKWebsiteDataTypeOfflineWebApplicationCache])
        }
        // Success is reported once both the history store and WebKit are done.
        let pending = DispatchGroup()
        var historyCleared = true
        if args["history"] as? Bool == true {
            Predict.forget()   // what preloading learned comes from history (docs/predictive-preload.md)
            PasskeyRelay.forgetSites()
            // On the history store's own queue: quitting waits for it (HistoryStore.flushSync).
            pending.enter()
            let done: (Bool) -> Void = { success in historyCleared = success; pending.leave() }
            if hours > 0 { HistoryStore.shared.delete(since: since, completion: done) }
            else { HistoryStore.shared.clear(completion: done) }
        }
        if args["downloads"] as? Bool == true { DownloadManager.shared.clearFinished(since: since) }
        // Permissions carry no date: always all of them (the dialog says so).
        if args["siteSettings"] as? Bool == true { SitePermissions.shared.clearAll() }
        if args["cookies"] as? Bool == true { SessionCredentials.forget(in: Features.dataStore) }
        if args["cookies"] as? Bool == true { LoginSync.shared.willClearLocally(sites: nil) }   // stays on this Mac
        pending.enter()
        Features.dataStore.removeData(ofTypes: types, modifiedSince: since) { pending.leave() }
        // Chromium tabs keep theirs in the engine (its history goes with Kite's, its site settings with SitePermissions).
        var chromiumCleared = true
        let kinds: [ChromiumData.Kind] = (args["cookies"] as? Bool == true ? [.siteData] : []) + (args["cache"] as? Bool == true ? [.cache] : [])
        if !kinds.isEmpty {
            pending.enter()
            ChromiumData.clear(kinds, since: hours > 0 ? since : nil) { chromiumCleared = $0; pending.leave() }
        }
        pending.notify(queue: .main) {
            MainActor.assumeIsolated {
                let failure = !historyCleared ? "Could not delete browsing history." : !chromiumCleared ? "Could not delete the data of Chromium tabs." : nil
                reply(failure == nil, failure)
            }
        }
    }
}

/// "Make Kite the default browser" (settings, welcome). macOS asks the user to
/// confirm ("Use Kite" / "Keep Safari"); declining reports false.
@MainActor
enum DefaultBrowser {
    #if DEBUG
    /// Self-tests: replaces the system call, so a test never changes the real default browser.
    static var testSetter: ((@escaping @MainActor (Bool) -> Void) -> Void)?
    static var testIsDefault: Bool?
    #endif

    /// The app that opens web links now.
    static var currentApp: URL? {
        URL(string: "https://example.com").flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
    }

    static var isDefault: Bool {
        #if DEBUG
        if let testIsDefault { return testIsDefault }
        #endif
        guard let handler = currentApp else { return false }
        return Bundle(url: handler)?.bundleIdentifier == Bundle.main.bundleIdentifier
    }

    /// Only a bundled app can be the default browser.
    static var canSet: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    /// Test and benchmark runs (background, own data folder, headless) never change the system's default.
    static var isTestRun: Bool { AppDelegate.isTestBackground || AppPaths.isOverridden || AgentHeadless.requested }

    static func makeDefault(completion: @escaping @MainActor (Bool) -> Void) {
        #if DEBUG
        if let testSetter { testSetter(completion); return }
        #endif
        guard canSet, !isTestRun else { completion(false); return }
        let app = Bundle.main.bundleURL
        let finish: @Sendable (Bool) -> Void = { ok in DispatchQueue.main.async { MainActor.assumeIsolated { completion(ok) } } }
        // http first: that is the change macOS asks the user to confirm (it covers https too).
        NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "http") { error in
            guard error == nil else { finish(false); return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let https = URL(string: "https://example.com").flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
                    let html: @Sendable () -> Void = {
                        // Local .html files too (no confirmation for document types); failure is not fatal.
                        NSWorkspace.shared.setDefaultApplication(at: app, toOpen: .html) { _ in finish(true) }
                    }
                    if https.flatMap({ Bundle(url: $0)?.bundleIdentifier }) == Bundle.main.bundleIdentifier { html(); return }
                    NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "https") { error in
                        guard error == nil else { finish(false); return }
                        html()
                    }
                }
            }
        }
    }
}
