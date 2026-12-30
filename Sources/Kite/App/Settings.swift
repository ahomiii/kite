import AppKit
import WebKit

// One settings implementation for every interface preset: the kite://settings page
// (Resources/Pages/settings.html) and the values below, always shown in a browser
// tab (one per window, reused). The page's look follows <html data-ui>, which
// InternalPages sets and updates live when the preset changes.

extension Notification.Name {
    /// Sidebar width / hidden changed from Settings (not while dragging the sidebar).
    static let arcSidebarSettingsDidChange = Notification.Name("KiteArcSidebarSettingsDidChange")
}

// MARK: - Values

/// Every user setting the settings page shows, by key. The same list for every
/// preset and entry point; `settings.get` / `settings.set` and the self-test use it.
@MainActor
enum SettingsStore {
    struct Entry {
        let key: String
        let get: @MainActor () -> Any
        /// false: invalid value, nothing changed.
        let set: @MainActor (Any?) -> Bool
    }

    private static var prefs: Preferences { .shared }

    private static func int(_ value: Any?, _ range: ClosedRange<Int>) -> Int? {
        guard let number = value as? NSNumber, number.doubleValue.isFinite,
              number.doubleValue >= Double(range.lowerBound), number.doubleValue <= Double(range.upperBound) else { return nil }
        return number.intValue
    }

    private static func toggle(_ key: String, get: @escaping @MainActor () -> Bool, set: @escaping @MainActor (Bool) -> Void) -> Entry {
        Entry(key: key, get: get, set: { value in
            guard let bool = value as? Bool else { return false }
            set(bool)
            return true
        })
    }

    /// A flag stored directly in UserDefaults (owned by a preset's code), announced
    /// with preferencesDidChange like the Preferences setters.
    private static func flag(_ key: String, default fallback: Bool) -> Entry {
        toggle(key, get: { UserDefaults.standard.object(forKey: key) == nil ? fallback : UserDefaults.standard.bool(forKey: key) },
               set: { UserDefaults.standard.set($0, forKey: key); NotificationCenter.default.post(name: .preferencesDidChange, object: nil) })
    }

    private static func choice<T: RawRepresentable>(_ key: String, _ type: T.Type, get: @escaping @MainActor () -> T,
                                                    set: @escaping @MainActor (T) -> Void) -> Entry where T.RawValue == String {
        Entry(key: key, get: { get().rawValue }, set: { value in
            guard let raw = value as? String, let parsed = T(rawValue: raw) else { return false }
            set(parsed)
            return true
        })
    }

    static let entries: [Entry] = [
        Entry(key: "interface", get: { prefs.interface.rawValue }, set: { value in
            guard let raw = value as? String, let preset = Interface(named: raw) else { return false }
            prefs.interface = preset
            return true
        }),
        choice("appearance", AppearanceMode.self, get: { prefs.appearance }, set: { mode in
            prefs.appearance = mode
            // Arc's own Light / Dark / Auto switch follows the app-wide choice.
            ArcAppearanceMode.current = mode == .light ? .light : mode == .dark ? .dark : .auto
        }),
        toggle(WebsiteDarkMode.key, get: { WebsiteDarkMode.enabled }, set: WebsiteDarkMode.setEnabled),
        Entry(key: EdgeFullScreen.key, get: {
            EdgeFullScreen.available(on: .main) && UserDefaults.standard.bool(forKey: EdgeFullScreen.key)
        }, set: { value in
            guard let enabled = value as? Bool, !enabled || EdgeFullScreen.available(on: .main) else { return false }
            UserDefaults.standard.set(enabled, forKey: EdgeFullScreen.key)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
            return true
        }),
        toggle("showBookmarksBar", get: { prefs.showBookmarksBar }, set: { prefs.showBookmarksBar = $0 }),
        toggle("arcSidebarHidden", get: { prefs.arcSidebarHidden }, set: {
            prefs.arcSidebarHidden = $0
            NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
        }),
        toggle("arcSidebarOnRight", get: { prefs.arcSidebarOnRight }, set: {
            prefs.arcSidebarOnRight = $0
            NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
        }),
        Entry(key: "arcSidebarWidth", get: { Int(prefs.arcSidebarWidth.rounded()) }, set: { value in
            guard let width = int(value, Int(ArcMetrics.minSidebarWidth)...Int(ArcMetrics.maxSidebarWidth)) else { return false }
            prefs.arcSidebarWidth = CGFloat(width)
            NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
            return true
        }),
        choice(ArcSidebarColor.key, ArcSidebarColor.self, get: { prefs.arcSidebarColor }, set: {
            prefs.arcSidebarColor = $0
            if $0 == .page { ArcGlassMap.warm() }
            NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
        }),
        toggle("arcColorfulSidebar", get: { prefs.arcColorfulSidebar }, set: {
            prefs.arcColorfulSidebar = $0
            NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
        }),
        toggle("separateFavoritesPerSpace", get: { prefs.separateFavoritesPerSpace }, set: { on in
            prefs.separateFavoritesPerSpace = on
            for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] { controller.model.setSeparatesFavorites(on) }
        }),
        toggle("selectRecentTabOnClose", get: { prefs.selectRecentTabOnClose }, set: { prefs.selectRecentTabOnClose = $0 }),
        toggle("restoreSession", get: { prefs.restoreSession }, set: { prefs.restoreSession = $0 }),
        toggle("passkeyRelay", get: { prefs.passkeyRelay }, set: {
            prefs.passkeyRelay = $0
            let delegate = NSApp.delegate as? AppDelegate
            PasskeyRelay.shared.settingChanged(tabs: delegate?.windows.flatMap(\.model.allTabs).compactMap(\.webView) ?? [])
        }),
        toggle(LoginSync.prefKey, get: { LoginSync.shared.enabled }, set: { LoginSync.shared.enabled = $0 }),
        toggle("ntpShowTopSites", get: { NTPSettings.showTopSites }, set: { NTPSettings.showTopSites = $0 }),
        toggle("ntpShowClock", get: { NTPSettings.showClock }, set: { NTPSettings.showClock = $0 }),
        choice("searchEngine", SearchEngine.self, get: { prefs.searchEngine }, set: { prefs.searchEngine = $0 }),
        toggle("searchSuggestions", get: { prefs.searchSuggestions }, set: { prefs.searchSuggestions = $0 }),
        choice(PerformanceMode.defaultsKey, PerformanceMode.self, get: { prefs.performanceMode }, set: { prefs.performanceMode = $0 }),
        toggle("developerTools", get: { prefs.developerTools }, set: { prefs.developerTools = $0; DevTools.applyToAll() }),
        toggle("adBlocking", get: { prefs.adBlocking }, set: { prefs.adBlocking = $0 }),
        toggle("blockCookieBanners", get: { prefs.blockCookieBanners }, set: { prefs.blockCookieBanners = $0 }),
        toggle("stripTrackingParameters", get: { prefs.stripTrackingParameters }, set: { prefs.stripTrackingParameters = $0 }),
        toggle("blockCloakedTrackers", get: { prefs.blockCloakedTrackers }, set: { prefs.blockCloakedTrackers = $0 }),
        toggle("globalPrivacyControl", get: { prefs.globalPrivacyControl }, set: { prefs.globalPrivacyControl = $0 }),
        toggle("httpsFirst", get: { prefs.httpsFirst }, set: { prefs.httpsFirst = $0 }),
        choice("advancedPrivacy", AdvancedPrivacy.self, get: { prefs.advancedPrivacy }, set: { prefs.advancedPrivacy = $0 }),
        flag(PageFullscreen.fKeyDefault, default: true),
        flag(LittleWindowController.externalLinksKey, default: false),
        toggle("agentAPIEnabled", get: { prefs.agentAPIEnabled }, set: { prefs.agentAPIEnabled = $0 }),
        toggle("agentRequireApproval", get: { prefs.agentRequireApproval }, set: { prefs.agentRequireApproval = $0 }),
        toggle("agentTabsVisible", get: { prefs.agentTabsVisible }, set: { prefs.agentTabsVisible = $0 }),
        toggle("agentNotice", get: { prefs.agentNotice }, set: { prefs.agentNotice = $0 }),
        toggle("automaticallyUpdates", get: { UpdaterController.shared.automaticallyUpdates }, set: { UpdaterController.shared.automaticallyUpdates = $0 }),
        toggle("betaUpdates", get: { UpdaterController.shared.receivesBetaUpdates }, set: {
            UpdaterController.shared.receivesBetaUpdates = $0
            ImproveKite.shared.consentChanged()   // the beta channel includes anonymous telemetry
        }),
        // Unified single telemetry toggle (shown on and locked while on the beta channel).
        toggle(ImproveKite.telemetryKey, get: { ImproveKite.shared.isEnabled }, set: { ImproveKite.shared.telemetryChoice = $0 }),
        Entry(key: "agentPort", get: { prefs.agentPort }, set: { value in
            guard let port = int(value, Preferences.agentPortRange) else { return false }
            prefs.agentPort = port
            return true
        }),
        Entry(key: "sleepTabsAfterMinutes", get: { prefs.sleepTabsAfterMinutes }, set: { value in
            guard let minutes = int(value, Preferences.sleepTabsRange) else { return false }
            prefs.sleepTabsAfterMinutes = minutes
            return true
        }),
        toggle(VideoDownloadPrefs.enabledKey, get: { VideoDownloadPrefs.enabled }, set: VideoSniffer.setEnabled),
        // Settings ▸ Keyboard shortcuts: the user's keys by command (Shortcuts); {} = Kite's own.
        Entry(key: Shortcuts.defaultsKey, get: { Shortcuts.overrides }, set: Shortcuts.replaceAll),
        flag("showVideoDownloadButton", default: false),
        flag(SplitManager.optionClickKey, default: true),
        Entry(key: "downloadLocationMode", get: { prefs.downloadLocationMode.rawValue }, set: { value in
            guard let raw = value as? String, let mode = Preferences.DownloadLocationMode(rawValue: raw) else { return false }
            prefs.downloadLocationMode = mode
            return true
        }),
        Entry(key: "agentAllowedClients", get: { AgentAccess.shared.allowedClients }, set: { value in
            // Removing entries only: the page lists them with a Remove button.
            let keep = Set(value as? [String] ?? [])
            AgentAccess.shared.allowedClients = AgentAccess.shared.allowedClients.filter(keep.contains)
            return true
        }),
    ]

    static var keys: [String] { entries.map(\.key) }

    // MARK: Reset all settings (Settings ▸ General)

    /// What Reset all settings leaves as it is: the layout (picked at setup, like the rest of
    /// setup's state), consent the user gave (usage analytics, and the beta channel that includes
    /// it), iCloud sync (turning it off changes the other devices too) and the always-allowed
    /// agents (a list the user built). Nothing outside `entries` is touched either: bookmarks,
    /// history, passwords, spaces, tabs, imported data, site permissions, setup and terms state,
    /// the analytics install id.
    static let keptOnReset: Set<String> = ["interface", ImproveKite.telemetryKey, "betaUpdates", LoginSync.prefKey, "agentAllowedClients"]

    /// A setting's default when it isn't the registered one (or isn't in UserDefaults at all).
    private static let resetDefaults: [String: @MainActor () -> Any] = [
        PerformanceMode.defaultsKey: { PerformanceMode.performance.rawValue },   // a new install's (Onboarding.applyFirstRunDefaults)
        "agentRequireApproval": { true },
        "automaticallyUpdates": { true },
        Shortcuts.defaultsKey: { [String: String]() },
    ]

    /// The values before the last reset, for Undo (until the next reset or quit).
    private(set) static var beforeReset: [String: Any]?

    /// Every setting back to its default, each through its own setter so what follows a setting
    /// (open pages, the sidebar, the agent server…) follows it now. Returns how many changed.
    @discardableResult
    static func resetAll() -> Int {
        let resettable = entries.filter { !keptOnReset.contains($0.key) }
        var before: [String: Any] = [:]
        for entry in resettable { before[entry.key] = entry.get() }
        let defaults = UserDefaults.standard
        for entry in resettable { defaults.removeObject(forKey: entry.key) }
        var changed = 0
        for entry in resettable {
            let value = resetDefaults[entry.key]?() ?? entry.get()
            _ = entry.set(value)
            if !same(before[entry.key], entry.get()) { changed += 1 }
        }
        beforeReset = before
        return changed
    }

    /// Undo for `resetAll`: every value as it was.
    @discardableResult
    static func undoReset() -> Bool {
        guard let before = beforeReset else { return false }
        beforeReset = nil
        // Back in the order of `entries` (the sidebar color reads after its old switch).
        for entry in entries { if let value = before[entry.key] { _ = entry.set(value) } }
        return true
    }

    private static func same(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case let (x as NSObject, y as NSObject): return x.isEqual(y)
        case (nil, nil): return true
        default: return false
        }
    }

    static func value(_ key: String) -> Any? { entries.first { $0.key == key }?.get() }

    @discardableResult
    static func set(_ key: String, _ value: Any?) -> Bool { entries.first { $0.key == key }?.set(value) ?? false }

    /// `settings.get`: every value plus what the page shows next to them.
    static func snapshot() -> [String: Any] {
        var out: [String: Any] = [:]
        for entry in entries { out[entry.key] = entry.get() }
        let blocker = WebEngine.shared.blocker
        out["horizontalEdgeAvailable"] = EdgeFullScreen.allowsHorizontal(on: .main)
        out["interfaces"] = Interface.allCases.map { ["id": $0.rawValue, "title": $0.title] }
        out["engines"] = SearchEngine.allCases.map { ["id": $0.rawValue, "title": $0.title] }
        out["keywords"] = SearchKeywords.engines.map { ["keyword": $0.keyword, "name": $0.name] }
        out["sidebarWidthRange"] = [Int(ArcMetrics.minSidebarWidth), Int(ArcMetrics.maxSidebarWidth)]
        out["blockedTotal"] = blocker.totalBlocked
        out["blocker"] = blocker.status
        out["shieldsOff"] = blocker.disabledSites
        out["downloadsFolder"] = prefs.downloadFolderDescription
        out["downloadCustomFolder"] = prefs.downloadCustomFolder.isEmpty ? "" : (prefs.downloadCustomFolder as NSString).abbreviatingWithTildeInPath
        out["version"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        out["build"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        out["updaterAvailable"] = UpdaterController.shared.isAvailable
        out["agentConnectedClients"] = AgentHub.shared.activeClients
        out["agentActivity"] = AgentActivity.json()
        out["agentServer"] = AgentServer.shared.status
        out["agentSetupCommand"] = AgentServer.setupCommand
        out["agentSetupPrompt"] = AgentGuide.setupPrompt
        out["loginSyncInfo"] = LoginSync.shared.settingsJSON()
        out["predictStats"] = Predict.stats
        out["ntpWallpaper"] = Wallpaper.customName ?? ""   // "": Kite's landscape
        out["whatsNew"] = WhatsNew.json()
        out["canUndoReset"] = beforeReset != nil
        return out
    }

    /// The settings page's own commands that aren't a value (`settings.*` are InternalPages').
    /// Only from a kite://settings page an agent never drove: they delete data or trigger updates.
    static func handle(_ cmd: String, webView: WKWebView?, reply: @escaping @MainActor (Any?, String?) -> Void) -> Bool {
        switch cmd {
        case "predict.forget":
            guard let webView, Settings.isSettings(webView.url), !AgentHooks.isControlled(webView) else { reply(nil, "forbidden"); return true }
            Predict.forget()   // Settings ▸ Performance ▸ Reset what Kite learned
            reply(true, nil)
            return true
        case "downloads.chooseFolder":
            guard let webView, Settings.isSettings(webView.url), !AgentHooks.isControlled(webView) else { reply(nil, "forbidden"); return true }
            if AppDelegate.isTestBackground { reply(nil, nil); return true }
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = "Choose"
            panel.message = "Choose the default folder for downloaded files"
            panel.directoryURL = prefs.resolvedDownloadFolder
            let finish: @MainActor (NSApplication.ModalResponse) -> Void = { response in
                guard response == .OK, let url = panel.url else { reply(nil, nil); return }
                prefs.downloadCustomFolder = url.path
                prefs.downloadLocationMode = .custom
                reply(["path": (url.path as NSString).abbreviatingWithTildeInPath,
                       "display": prefs.downloadFolderDescription], nil)
            }
            if let window = webView.window {
                panel.beginSheetModal(for: window, completionHandler: finish)
            } else {
                finish(panel.runModal())
            }
            return true
        case "improve.delete":
            guard let webView, Settings.isSettings(webView.url), !AgentHooks.isControlled(webView) else { reply(nil, "forbidden"); return true }
            ImproveKite.shared.deleteSharedData { error in reply(error == nil, error) }
            return true
        case "wallpaper.choose":   // Settings ▸ Appearance ▸ New tab page ▸ Background image
            guard let webView, Settings.isSettings(webView.url), !AgentHooks.isControlled(webView) else { reply(nil, "forbidden"); return true }
            Wallpaper.choose(for: webView.window) { name, error in reply(name, error) }
            return true
        case "wallpaper.reset":
            guard let webView, Settings.isSettings(webView.url), !AgentHooks.isControlled(webView) else { reply(nil, "forbidden"); return true }
            Wallpaper.reset()
            reply(true, nil)
            return true
        case "settings.reset", "settings.undoReset":   // Settings ▸ General ▸ Reset all settings, and its Undo
            guard let webView, Settings.isSettings(webView.url), !AgentHooks.isControlled(webView) else { reply(nil, "forbidden"); return true }
            if cmd == "settings.reset" { reply(resetAll(), nil) } else { reply(undoReset(), nil) }
            return true
        case "whatsNew.seen":   // Settings ▸ What's new was opened
            guard let webView, Settings.isSettings(webView.url) else { reply(nil, "forbidden"); return true }
            WhatsNew.markSeen()
            reply(true, nil)
            return true
        case "updater.check":
            guard let webView, Settings.isSettings(webView.url), !AgentHooks.isControlled(webView) else { reply(nil, "forbidden"); return true }
            UpdaterController.shared.checkForUpdates()
            reply(true, nil)
            return true
        default:
            return false
        }
    }
}

// MARK: - Opening settings

/// Settings always open as a tab, in every preset (like Chrome / Brave): one
/// kite://settings tab per window, reused. Arc's own settings window is
/// deliberately not reproduced: the same page, in that preset's look, in a tab.
@MainActor
enum Settings {
    /// Settings ▸ Downloads (⌥⌘L, the menus, the downloads bubble, kite://downloads).
    static let downloadsSection = "downloads"

    static func isSettings(_ url: URL?) -> Bool {
        url?.scheme?.lowercased() == InternalPages.scheme && url?.host?.lowercased() == "settings"
    }

    /// Section ids are plain words (they go into a URL fragment and a JS string).
    private static func clean<S: StringProtocol>(_ section: S?) -> String? {
        guard let section, !section.isEmpty, section.count <= 64,
              section.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return String(section)
    }

    /// The section a settings URL asks for: kite://settings#privacy, or Chrome's
    /// sub-page form kite://settings/privacy (settings.html maps Chrome's names).
    static func section(of url: URL) -> String? {
        clean(url.fragment) ?? clean(url.pathComponents.dropFirst().first)
    }

    static func url(section: String?) -> URL {
        var text = "\(InternalPages.scheme)://settings"
        if let section = clean(section) { text += "#" + section }
        return URL(string: text)!
    }

    /// Menus and buttons: ⌘, (app menu), Brave's ⋮ menu, the command bar, Shields /
    /// site info / start page links, Clear Browsing Data, Manage Profiles…
    /// (`BrowserWindowController.openSettings(section:)`). Opens the settings tab, or
    /// switches to the one already open, in a new tab unless the current one is a New
    /// Tab Page (Chrome's singleton tab).
    static func open(section: String? = nil, from controller: BrowserWindowController? = nil) {
        show(section: clean(section), from: controller, newTab: nil)
    }

    /// kite://settings URLs the app opens (address bar, bookmarks, links in Kite's
    /// pages, the command line): `BrowserWindowController.open` and
    /// `AppDelegate.openExternal` route them here. An open settings tab is reused;
    /// otherwise the URL loads where it was asked to (`newTab`).
    static func open(_ url: URL, newTab: Bool, from controller: BrowserWindowController?) {
        show(section: section(of: url), from: controller, newTab: newTab)
    }

    /// The window settings open in: the asking (or front) browser window, unless it is
    /// private: settings are the profile's, so like Chrome they open in the most
    /// recent normal window instead (a new one if there is none). Peek, popovers and
    /// panels belong to a browser window, so they open in it.
    static func window(for controller: BrowserWindowController?) -> BrowserWindowController? {
        let app = NSApp.delegate as? AppDelegate
        if let own = controller ?? app?.frontController, !own.model.isPrivate { return own }
        // Open windows only (a closed one can linger in AppKit's lists), front to back.
        let open = (app?.windows ?? []).filter { !$0.model.isPrivate && !AgentHeadless.isHiddenWindow($0.window) }
        let order = NSApp.orderedWindows
        let rank = { (controller: BrowserWindowController) in order.firstIndex { $0 === controller.window } ?? .max }
        let normal = open.min { rank($0) < rank($1) } ?? open.last
        return normal ?? app?.openWindow(model: BrowserModel(isPrivate: false))
    }

    /// The window's settings tab: in the current space first, else anywhere in the window.
    static func tab(in model: BrowserModel) -> Tab? {
        model.stripTabs.first { isSettings($0.url) } ?? model.allTabs.first { isSettings($0.url) }
    }

    /// `newTab` nil: a new tab unless the selected one is a New Tab Page.
    private static func show(section: String?, from controller: BrowserWindowController?, newTab: Bool?) {
        let asking = controller ?? (NSApp.delegate as? AppDelegate)?.frontController
        // Downloads lists the downloads of its window's kind (InternalPages), so a
        // private window shows it in its own settings tab, with its own downloads (as
        // kite://downloads did); everything else opens in a normal window.
        let own = section?.lowercased() == downloadsSection && asking?.model.isPrivate == true ? asking : nil
        guard let target = own ?? window(for: asking) else { return }
        let model = target.model
        if target.peekView != nil { target.closePeek(animated: false) }
        if let existing = tab(in: model) {
            model.select(existing)
            if let section {
                if let webView = existing.webView, isSettings(webView.url), !webView.isLoading {
                    // Re-triggers the section even if the hash didn't change.
                    webView.evaluateJavaScript(selectScript(section))
                } else {
                    existing.load(url(section: section))
                }
            }
        } else {
            // From a private window: a new tab in the normal window, never in place.
            let fresh = newTab.map { $0 || target !== asking } ?? true
            target.openDirectly(url(section: section), newTab: fresh && !(model.selectedTab?.isNewTabPage ?? false))
        }
        if !AppDelegate.isBackground { target.window?.makeKeyAndOrderFront(nil) }
    }

    /// Opens Settings ▸ About with the Privacy Notice displayed inline and the single
    /// telemetry switch visible right beside it (used by the Privacy Notice update popup).
    static func openPrivacyReview(from controller: BrowserWindowController? = nil) {
        let asking = controller ?? (NSApp.delegate as? AppDelegate)?.frontController
        guard let target = window(for: asking) else { return }
        let model = target.model
        if target.peekView != nil { target.closePeek(animated: false) }
        if let existing = tab(in: model) {
            model.select(existing)
            if let webView = existing.webView, isSettings(webView.url), !webView.isLoading {
                webView.evaluateJavaScript("window.KiteSettings && KiteSettings.openPrivacyReview()")
            } else {
                existing.load(URL(string: "\(InternalPages.scheme)://settings?reviewPrivacy=1#about")!)
            }
        } else {
            let reviewURL = URL(string: "\(InternalPages.scheme)://settings?reviewPrivacy=1#about")!
            target.openDirectly(reviewURL, newTab: !(model.selectedTab?.isNewTabPage ?? false))
        }
        if !AppDelegate.isBackground { target.window?.makeKeyAndOrderFront(nil) }
    }

    /// Shows a section (or category) in an open settings page; `id` is already clean.
    static func selectScript(_ id: String) -> String {
        "window.KiteSettings ? KiteSettings.select('\(id)') : (location.hash = '\(id)')"
    }
}
