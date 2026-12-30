import AppKit

extension Notification.Name {
    /// Posted when the user switches interface preset (Interface).
    static let interfaceDidChange = Notification.Name("KiteInterfaceDidChange")
    static let preferencesDidChange = Notification.Name("KitePreferencesDidChange")
}

/// UI presets. Every preset offers the same features and settings; only the
/// layout and look differ (see docs/presets.md). Internally they keep the names
/// of the browsers they follow (brave, arc); the user sees them as Horizontal
/// (tabs across the top) and Vertical (tabs in a sidebar).
enum Interface: String, CaseIterable {
    case brave, arc

    /// The name the user sees (menus, settings, onboarding, agent API).
    var title: String {
        switch self {
        case .brave: "Horizontal"
        case .arc: "Vertical"
        }
    }

    /// A preset by name (stored default, settings page, agent API, menu),
    /// case-insensitive: the raw value (brave, arc) or the shown name
    /// (horizontal, vertical). The removed Safari, Chrome and Firefox presets map
    /// to Brave, the remaining classic tab-strip layout, so old settings keep working.
    init?(named name: String) {
        let name = name.lowercased()
        if let preset = Interface(rawValue: name) ?? Interface.allCases.first(where: { $0.title.lowercased() == name }) {
            self = preset
        } else if Self.removedPresets.contains(name) {
            self = .brave
        } else {
            return nil
        }
    }

    /// Raw values of presets Kite no longer has.
    static let removedPresets: Set<String> = ["safari", "chrome", "firefox"]

    /// Arc-style window: tabs live in a sidebar with favorites/pinned/Today
    /// sections, ⌘T opens the command bar, closing the last tab keeps the window.
    /// Every other preset is a classic tab-strip browser.
    var isSidebarStyle: Bool { self == .arc }

    /// Next preset for View ▸ Interface ▸ Next Interface (⇧⌘U).
    var next: Interface {
        let all = Interface.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

/// Light / dark for the whole app (windows and Kite's pages), or follow macOS.
enum AppearanceMode: String, CaseIterable {
    case system, light, dark

    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// Where Safari's advanced tracking and fingerprinting protection applies (Settings ▸ Privacy).
enum AdvancedPrivacy: String, CaseIterable {
    case privateOnly = "private", all, off
}

enum SearchEngine: String, CaseIterable {
    case google, brave, duckduckgo, bing, kagi, startpage

    var title: String {
        switch self {
        case .google: "Google"
        case .brave: "Brave Search"
        case .duckduckgo: "DuckDuckGo"
        case .bing: "Bing"
        case .kagi: "Kagi"
        case .startpage: "Startpage"
        }
    }

    func searchURL(_ query: String) -> URL {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? query
        let base: String
        switch self {
        case .google: base = "https://www.google.com/search?q="
        case .brave: base = "https://search.brave.com/search?q="
        case .duckduckgo: base = "https://duckduckgo.com/?q="
        case .bing: base = "https://www.bing.com/search?q="
        case .kagi: base = "https://kagi.com/search?q="
        case .startpage: base = "https://www.startpage.com/do/search?q="
        }
        return URL(string: base + q)!
    }

    /// Endpoint returning OpenSearch-style JSON `[query, [suggestions…]]`.
    func suggestURL(_ query: String) -> URL? {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? query
        switch self {
        case .google: return URL(string: "https://suggestqueries.google.com/complete/search?client=firefox&q=" + q)
        case .brave: return URL(string: "https://search.brave.com/api/suggest?q=" + q)
        case .duckduckgo: return URL(string: "https://duckduckgo.com/ac/?type=list&q=" + q)
        case .bing: return URL(string: "https://api.bing.com/osjson.aspx?query=" + q)
        case .kagi: return URL(string: "https://kagi.com/api/autosuggest?q=" + q)
        case .startpage: return URL(string: "https://www.startpage.com/osuggestions?q=" + q)
        }
    }
}

extension CharacterSet {
    static let urlQueryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&+=?#")
        return set
    }()
}

/// Test and debug switches (`-KiteBackground YES`, `-KitePasswordTest YES`,
/// `-KiteDataDir <dir>`, …). They are honored only when passed as launch arguments:
/// a value persisted in the app's defaults (which any local process can write with
/// `defaults write`) is ignored, so it can't silently turn off approval prompts or
/// enable test hooks.
enum LaunchArguments {
    /// The launch arguments as the process started, read once (main.swift calls `capture()` first thing): the
    /// Chromium engine replaces the process's argument list with its own when it starts, and the argument domain
    /// read after that no longer has Kite's switches.
    nonisolated(unsafe) private static var captured: [String: Any]?

    static func capture() {
        guard captured == nil else { return }
        captured = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        _ = CommandLine.arguments
        _ = ProcessInfo.processInfo.arguments
    }

    /// After Chromium started: puts Kite's launch arguments back into UserDefaults' argument domain when the engine's
    /// own argument list replaced them (settings passed as arguments, such as `-restoreSession NO`, count again).
    static func restoreDomainIfChanged() {
        guard let captured else { return }
        let defaults = UserDefaults.standard
        let now = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        guard !(now as NSDictionary).isEqual(to: captured) else { return }
        NSLog("Kite: the launch arguments changed after Chromium started (\(captured.count) → \(now.count) keys); restored")
        defaults.setVolatileDomain(captured, forName: UserDefaults.argumentDomain)
    }

    private static func value(_ key: String) -> Any? {
        if captured == nil { capture() }
        return captured?[key]
    }

    static func bool(_ key: String) -> Bool {
        switch value(key) {
        case let n as NSNumber: return n.boolValue
        case let s as String: return ["yes", "true", "1"].contains(s.lowercased())
        default: return false
        }
    }

    static func string(_ key: String) -> String? {
        switch value(key) {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    static func double(_ key: String) -> Double { string(key).flatMap(Double.init) ?? 0 }
}

/// User settings, backed by UserDefaults and read through cached properties.
@MainActor
final class Preferences {
    static let shared = Preferences()
    private let defaults = UserDefaults.standard

    private init() {
        defaults.register(defaults: [
            "interface": Interface.brave.rawValue,
            "searchEngine": SearchEngine.google.rawValue,
            "adBlocking": true,
            "blockCookieBanners": true,
            "stripTrackingParameters": true,
            "blockCloakedTrackers": false,
            "globalPrivacyControl": true,
            "httpsFirst": true,
            "advancedPrivacy": AdvancedPrivacy.privateOnly.rawValue,
            "sleepTabsAfterMinutes": Preferences.defaultSleepMinutes,
            "searchSuggestions": true,
            "developerTools": false,
            "arcSidebarWidth": 228.0,
            "arcArchiveAfterHours": 12,
            "arcSidebarHidden": false,
            "arcSidebarOnRight": false,
            "arcColorfulSidebar": false,
            "separateFavoritesPerSpace": false,
            "selectRecentTabOnClose": true,
            // Horizontal layout: the bar shows on every page once there are bookmarks (Vertical has favorites instead).
            "showBookmarksBar": true,
            "restoreSession": true,
            "agentAPIEnabled": true,
            "agentRequireApproval": true,
            "agentPort": 9333,
            "agentTabsVisible": false,
            "agentNotice": true,
            "downloadLocationMode": DownloadLocationMode.downloads.rawValue,
            "passkeyRelay": false,
        ])
        interface = Self.testLayout ?? Self.storedInterface(defaults)
        if interface == .brave && !EdgeFullScreen.allowsHorizontal(on: .main) { defaults.removeObject(forKey: EdgeFullScreen.key) }
        // Removed settings: a stored value is ignored, and dropped so it doesn't linger.
        for key in Self.removedKeys.keys where defaults.object(forKey: key) != nil { defaults.removeObject(forKey: key) }
        // The old sleep choices (5 or 20 minutes, 4 hours) are gone: back to the default.
        if let old = defaults.object(forKey: "sleepTabsAfterMinutes") as? Int, Self.retiredSleepChoices.contains(old) {
            defaults.removeObject(forKey: "sleepTabsAfterMinutes")
        }
    }

    static let retiredSleepChoices: Set<Int> = [5, 20, 240]

    /// The Vertical layout's own self-tests start from its window: without `-interface arc` they
    /// used to wait forever in the default Horizontal window. An explicit `-interface` still wins.
    static var testLayout: Interface? {
        guard LaunchArguments.string("interface") == nil,
              LaunchArguments.bool("KiteArcSelfTest") || LaunchArguments.bool("KiteArcGlassSelfTest") else { return nil }
        return .arc
    }

    /// The stored layout. A removed preset (Safari, Chrome, Firefox) becomes Brave
    /// (Horizontal), and that is stored, so the next launch reads "brave".
    static func storedInterface(_ defaults: UserDefaults) -> Interface {
        let stored = defaults.string(forKey: "interface") ?? ""
        let interface = Interface(named: stored) ?? .brave
        if Interface.removedPresets.contains(stored.lowercased()) { defaults.set(interface.rawValue, forKey: "interface") }
        return interface
    }

    /// Settings that no longer exist, with what replaced them (`settings_set` explains it).
    static let removedKeys: [String: String] = [
        "braveVerticalTabs": "Vertical tabs in the Horizontal layout were removed: use interface: vertical for a tab sidebar.",
        "braveVerticalTabsCollapsed": "Vertical tabs in the Horizontal layout were removed: use interface: vertical for a tab sidebar.",
        "safariCompactTabs": "The Safari layout was removed (its compact tab bar with it): Kite has the Horizontal and Vertical layouts.",
        "arcPageTint": "Always on now, without page colors: the Vertical layout's chrome is white behind a light page and black behind a dark one.",
    ]

    /// When the current layout was chosen in this run (launch, else the last switch):
    /// auto-unload only counts idle time from here on.
    var interfaceSince = Date()

    var interface: Interface {
        didSet {
            guard interface != oldValue else { return }
            if interface == .brave && !EdgeFullScreen.allowsHorizontal(on: .main) { defaults.removeObject(forKey: EdgeFullScreen.key) }
            interfaceSince = Date()
            defaults.set(interface.rawValue, forKey: "interface")
            NotificationCenter.default.post(name: .interfaceDidChange, object: nil)
        }
    }

    var searchEngine: SearchEngine {
        get { SearchEngine(rawValue: defaults.string(forKey: "searchEngine") ?? "") ?? .google }
        set { defaults.set(newValue.rawValue, forKey: "searchEngine"); changed() }
    }

    var adBlocking: Bool {
        get { defaults.bool(forKey: "adBlocking") }
        set { defaults.set(newValue, forKey: "adBlocking"); changed() }
    }

    /// Hide cookie-consent notices (EasyList Cookie), on by default as in Brave.
    var blockCookieBanners: Bool {
        get { defaults.bool(forKey: "blockCookieBanners") }
        set { defaults.set(newValue, forKey: "blockCookieBanners"); changed() }
    }

    /// Remove tracking parameters (`fbclid`, `gclid`, `utm_*` …) from links to other sites
    /// (Shields; Brave's query filter), on by default.
    var stripTrackingParameters: Bool {
        get { defaults.bool(forKey: "stripTrackingParameters") }
        set { defaults.set(newValue, forKey: "stripTrackingParameters"); changed() }
    }

    /// Block AdGuard's CNAME-cloaked trackers (Shields), off by default: the list costs ~50 MB per
    /// page process and ~4 s on a first launch, for no measured benefit.
    var blockCloakedTrackers: Bool {
        get { defaults.bool(forKey: "blockCloakedTrackers") }
        set { defaults.set(newValue, forKey: "blockCloakedTrackers"); changed() }
    }

    /// Tell sites not to sell or share the user's data: `Sec-GPC: 1` on every request and
    /// `navigator.globalPrivacyControl` (Global Privacy Control, as Brave), on by default.
    var globalPrivacyControl: Bool {
        get { defaults.bool(forKey: "globalPrivacyControl") }
        set { defaults.set(newValue, forKey: "globalPrivacyControl"); changed() }
    }

    /// Load http:// pages over HTTPS when the site supports it, else over http (HTTPSFirst), on by default.
    var httpsFirst: Bool {
        get { defaults.bool(forKey: "httpsFirst") }
        set { defaults.set(newValue, forKey: "httpsFirst"); changed() }
    }

    /// Safari's advanced tracking and fingerprinting protection (NavigationPrivacy.prepareAdvanced):
    /// in private windows by default, as in Safari.
    var advancedPrivacy: AdvancedPrivacy {
        get { AdvancedPrivacy(rawValue: defaults.string(forKey: "advancedPrivacy") ?? "") ?? .privateOnly }
        set { defaults.set(newValue.rawValue, forKey: "advancedPrivacy"); changed() }
    }

    /// 0 = never; at most 30 days (clamped on read too, so a bad stored value can't overflow).
    static let sleepTabsRange = 0...43_200
    /// Tabs unused this long sleep (Settings ▸ Performance): 3 hours.
    static let defaultSleepMinutes = 180
    /// …and in Efficiency mode, until the user picks a time: 1 hour.
    static let efficiencySleepMinutes = 60
    #if DEBUG
    var registeredSleepDefault: Int { (UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)["sleepTabsAfterMinutes"] as? Int) ?? -1 }
    #endif
    var sleepTabsAfterMinutes: Int {
        get {
            if performanceMode == .efficiency, !sleepTimeChosen { return Self.efficiencySleepMinutes }
            return min(max(defaults.integer(forKey: "sleepTabsAfterMinutes"), Self.sleepTabsRange.lowerBound), Self.sleepTabsRange.upperBound)
        }
        set { defaults.set(min(max(newValue, Self.sleepTabsRange.lowerBound), Self.sleepTabsRange.upperBound), forKey: "sleepTabsAfterMinutes"); changed() }
    }

    /// The user picked a sleep time (or a launch argument did); the registered default doesn't count.
    private var sleepTimeChosen: Bool {
        defaults.persistentDomain(forName: IsolatedDefaults.domainName)?["sleepTabsAfterMinutes"] != nil
            || defaults.volatileDomain(forName: UserDefaults.argumentDomain)["sleepTabsAfterMinutes"] != nil
    }

    var searchSuggestions: Bool {
        get { defaults.bool(forKey: "searchSuggestions") }
        set { defaults.set(newValue, forKey: "searchSuggestions"); changed() }
    }

    /// Web Inspector for pages (Settings ▸ Advanced, or the first ⌥⌘I, which asks).
    /// Off by default, like Safari's "Show features for web developers": see DevTools.
    var developerTools: Bool {
        get { defaults.bool(forKey: "developerTools") }
        set { defaults.set(newValue, forKey: "developerTools"); changed() }
    }

    var restoreSession: Bool {
        get { defaults.bool(forKey: "restoreSession") }
        set { defaults.set(newValue, forKey: "restoreSession"); changed() }
    }

    var arcSidebarWidth: CGFloat {
        get { CGFloat(defaults.double(forKey: "arcSidebarWidth")) }
        set { defaults.set(Double(newValue), forKey: "arcSidebarWidth") }
    }

    var arcSidebarHidden: Bool {
        get { defaults.bool(forKey: "arcSidebarHidden") }
        set { defaults.set(newValue, forKey: "arcSidebarHidden") }
    }

    /// Vertical layout: the sidebar sits on the right side of the window (Zen's `zen.tabs.vertical.right-side`).
    var arcSidebarOnRight: Bool {
        get { defaults.bool(forKey: "arcSidebarOnRight") }
        set { defaults.set(newValue, forKey: "arcSidebarOnRight") }
    }

    /// Vertical layout: what colors the sidebar and the window around the page (Settings ▸
    /// Vertical sidebar ▸ Sidebar color). Before it existed, one switch did both layouts: on, the
    /// page's colors; off, the space's color (gray spaces look plain). Read once from that switch,
    /// then kept on its own (Horizontal's "Colorful tabs and toolbar" keeps the old switch).
    var arcSidebarColor: ArcSidebarColor {
        get {
            if let raw = defaults.string(forKey: ArcSidebarColor.key), let color = ArcSidebarColor(rawValue: raw) { return color }
            let migrated = ArcSidebarColor.migrated(colorful: defaults.bool(forKey: "arcColorfulSidebar"))
            defaults.set(migrated.rawValue, forKey: ArcSidebarColor.key)
            return migrated
        }
        set { defaults.set(newValue.rawValue, forKey: ArcSidebarColor.key) }
    }

    /// Horizontal layout keeps its own fixed tint when page colors are switched off.
    var horizontalTint: SpaceColor {
        get { defaults.string(forKey: "horizontalTint").flatMap(SpaceColor.init(rawValue:)) ?? .gray }
        set { defaults.set(newValue.rawValue, forKey: "horizontalTint") }
    }

    /// Horizontal layout follows the top edge of the page.
    var arcColorfulSidebar: Bool {
        get { defaults.bool(forKey: "arcColorfulSidebar") }
        set { defaults.set(newValue, forKey: "arcColorfulSidebar") }
    }

    /// Each space keeps its own favorites (Zen's `zen.workspaces.separate-essentials`); off: one
    /// row for every space. Windows follow it through `BrowserModel.setSeparatesFavorites`.
    var separateFavoritesPerSpace: Bool {
        get { defaults.bool(forKey: "separateFavoritesPerSpace") }
        set { defaults.set(newValue, forKey: "separateFavoritesPerSpace"); changed() }
    }

    /// Closing the tab in front shows the tab used before it (Zen's
    /// `zen.tabs.select-recently-used-on-close`); off: the neighbor.
    var selectRecentTabOnClose: Bool {
        get { defaults.bool(forKey: "selectRecentTabOnClose") }
        set { defaults.set(newValue, forKey: "selectRecentTabOnClose"); changed() }
    }

    /// Legacy alias for `sleepTabsAfterMinutes` (merged into one Sleep setting).
    var arcArchiveAfterHours: Int {
        get { sleepTabsAfterMinutes / 60 }
        set { sleepTabsAfterMinutes = max(0, newValue) * 60 }
    }

    var showBookmarksBar: Bool {
        get { defaults.bool(forKey: "showBookmarksBar") }
        set { defaults.set(newValue, forKey: "showBookmarksBar"); changed() }
    }

    /// Passkeys through the user's Google Chrome until Kite has Apple's browser passkey entitlement
    /// (Passkeys/PasskeyRelay.swift, docs/passkey-relay.md). Off by default.
    var passkeyRelay: Bool {
        get { defaults.bool(forKey: "passkeyRelay") }
        set { defaults.set(newValue, forKey: "passkeyRelay"); changed() }
    }

    // MARK: Downloads location

    enum DownloadLocationMode: String, CaseIterable {
        case downloads, desktop, documents, custom, ask
    }

    /// Where downloads go by default (`downloads`, `desktop`, `documents`, `custom`, `ask`).
    var downloadLocationMode: DownloadLocationMode {
        get { DownloadLocationMode(rawValue: defaults.string(forKey: "downloadLocationMode") ?? "") ?? .downloads }
        set { defaults.set(newValue.rawValue, forKey: "downloadLocationMode"); changed() }
    }

    /// Folder chosen for `downloadLocationMode == .custom`.
    var downloadCustomFolder: String {
        get { defaults.string(forKey: "downloadCustomFolder") ?? "" }
        set { defaults.set(newValue, forKey: "downloadCustomFolder"); changed() }
    }

    /// Last folder picked in the `Ask every time` save dialog.
    var downloadLastAskFolder: String {
        get { defaults.string(forKey: "downloadLastAskFolder") ?? "" }
        set { defaults.set(newValue, forKey: "downloadLastAskFolder") }
    }

    /// Whether a user-initiated download should open a Finder save panel before saving.
    var shouldAskDownloadLocation: Bool {
        !AppPaths.isOverridden && !AppDelegate.isBackground && downloadLocationMode == .ask
    }

    /// Saves the directory the user just chose in an `Ask every time` save dialog.
    func recordLastAskFolder(_ folder: URL) {
        guard !AppPaths.isOverridden else { return }
        downloadLastAskFolder = folder.path
    }

    private static func existingDirectory(at path: String) -> URL? {
        guard !path.isEmpty else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Active folder for saving downloads (and starting folder for `Ask every time`).
    /// Always respects `-KiteDataDir` / `KITE_PROFILE_DIR` in tests and benchmarks.
    var resolvedDownloadFolder: URL {
        if AppPaths.isOverridden { return AppPaths.downloads }
        let fm = FileManager.default
        let fallback = fm.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        switch downloadLocationMode {
        case .downloads:
            return fallback
        case .desktop:
            return fm.urls(for: .desktopDirectory, in: .userDomainMask).first ?? fallback
        case .documents:
            return fm.urls(for: .documentDirectory, in: .userDomainMask).first ?? fallback
        case .custom:
            return Self.existingDirectory(at: downloadCustomFolder) ?? fallback
        case .ask:
            return Self.existingDirectory(at: downloadLastAskFolder) ?? fallback
        }
    }

    /// Human-readable description shown under Settings ▸ Downloads ▸ Location.
    var downloadFolderDescription: String {
        let tilde = (resolvedDownloadFolder.path as NSString).abbreviatingWithTildeInPath
        switch downloadLocationMode {
        case .ask:
            return "Ask every time (last: \(tilde))"
        case .custom where Self.existingDirectory(at: downloadCustomFolder) == nil:
            return "No folder chosen yet — falling back to \(tilde)"
        default:
            return tilde
        }
    }

    /// Settings ▸ Appearance ▸ Color mode. `-KiteAppearance light|dark` (tests) wins.
    var appearance: AppearanceMode {
        get { AppearanceMode(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .system }
        set {
            defaults.set(newValue.rawValue, forKey: "appearance")
            applyAppearance()
            changed()
        }
    }

    func applyAppearance() {
        guard LaunchArguments.string("KiteAppearance") == nil else { return }
        NSApp.appearance = appearance.appearance
    }

    /// Local MCP server for AI agents (Agent/AgentServer.swift).
    var agentAPIEnabled: Bool {
        get { defaults.bool(forKey: "agentAPIEnabled") }
        set { defaults.set(newValue, forKey: "agentAPIEnabled"); changed() }
    }

    /// Ask before a new agent client may control the browser.
    /// Kept with the allow-list in agent-access.json, bound to the token (AgentAccess).
    var agentRequireApproval: Bool {
        get { AgentAccess.shared.requireApproval }
        set { AgentAccess.shared.requireApproval = newValue; changed() }
    }

    /// Show AI agents' tabs to the user: in a tab group (both layouts)
    /// named after the agent in the front window, instead of an off-screen window
    /// (Agent/AgentWorkspace.swift). Off by default.
    var agentTabsVisible: Bool {
        get { defaults.bool(forKey: "agentTabsVisible") }
        set { defaults.set(newValue, forKey: "agentTabsVisible"); changed() }
    }

    /// The bar under the address bar while an agent uses Kite ("Don't show again" turns it off).
    var agentNotice: Bool {
        get { defaults.bool(forKey: "agentNotice") }
        set {
            defaults.set(newValue, forKey: "agentNotice"); changed()
            MainActor.assumeIsolated { AgentHub.shared.refreshIndicator() }
        }
    }

    static let agentPortRange = 1024...65535
    var agentPort: Int {
        get {
            let port = defaults.integer(forKey: "agentPort")
            return Self.agentPortRange.contains(port) ? port : 9333
        }
        set { guard Self.agentPortRange.contains(newValue) else { return }; defaults.set(newValue, forKey: "agentPort"); changed() }
    }

    private func changed() {
        NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
    }
}
