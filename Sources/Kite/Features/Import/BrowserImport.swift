import AppKit
import SQLite3

/// Finds other browsers' profiles on this Mac and reads their data: bookmarks
/// and history here; passwords, cookies and settings in ImportReaders.swift;
/// the one-click run in ImportEngine.swift, its window in ImportAssistant.swift.
///
/// Other browsers' files are only ever read, never written: SQLite databases are
/// copied (with their WAL) to a temporary folder first, because they are locked
/// while the browser runs; counting rows for the assistant opens them read-only
/// and `immutable` (no locks, no journal, no -shm file). Safari's files need Full
/// Disk Access; that case is reported, not prompted for. Nothing here runs at
/// launch.
enum BrowserImport {
    /// Safari's engine also covers Safari Technology Preview; Orion and DuckDuckGo are
    /// WebKit browsers with their own files.
    enum Engine: String { case chromium, firefox, safari, orion, duckduckgo }

    struct Source {
        var id: String          // "chrome/Default"
        var browser: String     // "Google Chrome"
        var profile: String     // "Person 1"
        var engine: Engine
        var directory: URL
        var hasBookmarks: Bool
        var hasHistory: Bool
        var needsAccess: Bool
        /// Catalog key ("chrome", "brave", "firefox", "zen", "safari"…).
        var key: String = ""
        /// Chromium: Keychain service of the browser's encryption key.
        var safeStorage: String? = nil
        var hasPasswords = false
        var hasCookies = false
        var hasSettings = false
        /// Number of profiles of this browser (names of the import folders).
        var profileCount = 1
        var bundleIDs: [String] = []
        /// Pinned tabs and favorites in spaces (Arc's sidebar, Dia's tabs.db).
        var hasSpaces = false
        var hasReadingList = false

        var json: [String: Any] {
            ["id": id, "browser": browser, "profile": profile, "bookmarks": hasBookmarks, "history": hasHistory,
             "needsAccess": needsAccess, "passwords": hasPasswords, "cookies": hasCookies, "settings": hasSettings,
             "readingList": hasReadingList, "spaces": hasSpaces]
        }

        /// "Google Chrome", or "Google Chrome (Work)" when the browser has several profiles.
        var displayName: String { profileCount > 1 ? "\(browser) (\(profile))" : browser }
        var isArc: Bool { key == "arc" }
    }

    struct Folder {
        var title: String
        var children: [Item] = []
    }

    indirect enum Item {
        case link(title: String, url: URL)
        case folder(Folder)
    }

    /// Bookmarks as read from another browser: its bar, and the other roots.
    struct Bookmarks {
        var bar: [Item] = []
        var others: [Folder] = []
        var readingList: [(URL, String)] = []
        var count: Int {
            func count(_ items: [Item]) -> Int {
                items.reduce(0) { total, item in
                    if case .folder(let folder) = item { return total + count(folder.children) }
                    return total + 1
                }
            }
            return count(bar) + others.reduce(0) { $0 + count($1.children) }
        }

        /// Every link, the bar's first, then the other folders', in order.
        var links: [(title: String, url: URL)] {
            func links(_ items: [Item]) -> [(title: String, url: URL)] {
                items.flatMap { item -> [(title: String, url: URL)] in
                    switch item {
                    case .link(let title, let url): return [(title, url)]
                    case .folder(let folder): return links(folder.children)
                    }
                }
            }
            return links(bar) + others.flatMap { links($0.children) }
        }
    }

    struct Visit {
        var url: String
        var title: String
        var count: Int
        var last: Double   // unix seconds
    }

    enum Failure: Error {
        case noAccess, unreadable
        /// A reason to show as is.
        case message(String)
    }

    // MARK: Locations

    /// The home folder discovery looks in. The import self-test points it at its fixtures.
    nonisolated(unsafe) static var testRoot: URL?
    static var home: URL { testRoot ?? FileManager.default.homeDirectoryForCurrentUser }
    static var support: URL { home.appendingPathComponent("Library/Application Support") }

    struct ChromiumBrowser {
        let key: String, name: String, path: String, safeStorage: String, bundleIDs: [String]
        /// Opera keeps its first profile in the browser folder itself (before Opera 103).
        var flat = false
        /// Profile folders besides "Default" and "Profile N" (ChatGPT Atlas: "user-<uuid>").
        var profilePrefix: String? = nil
        /// False when the browser's encryption key can't be read by another app (ChatGPT
        /// Atlas keeps it in OpenAI's own keychain access group): no passwords or cookies.
        var secretsReadable = true
    }

    /// Most used first: the first browser to bring a site's cookies "owns" that site.
    /// Every entry and why it is (or isn't) here: docs/import-browsers.md.
    static let chromiumBrowsers: [ChromiumBrowser] = [
        .init(key: "chrome", name: "Google Chrome", path: "Google/Chrome", safeStorage: "Chrome Safe Storage", bundleIDs: ["com.google.Chrome"]),
        .init(key: "chrome-beta", name: "Google Chrome Beta", path: "Google/Chrome Beta", safeStorage: "Chrome Safe Storage",
              bundleIDs: ["com.google.Chrome.beta"]),
        .init(key: "chrome-dev", name: "Google Chrome Dev", path: "Google/Chrome Dev", safeStorage: "Chrome Safe Storage",
              bundleIDs: ["com.google.Chrome.dev"]),
        .init(key: "chrome-canary", name: "Google Chrome Canary", path: "Google/Chrome Canary", safeStorage: "Chrome Safe Storage",
              bundleIDs: ["com.google.Chrome.canary"]),
        .init(key: "brave", name: "Brave", path: "BraveSoftware/Brave-Browser", safeStorage: "Brave Safe Storage",
              bundleIDs: ["com.brave.Browser"]),
        .init(key: "brave-beta", name: "Brave Beta", path: "BraveSoftware/Brave-Browser-Beta", safeStorage: "Brave Safe Storage",
              bundleIDs: ["com.brave.Browser.beta"]),
        .init(key: "brave-nightly", name: "Brave Nightly", path: "BraveSoftware/Brave-Browser-Nightly", safeStorage: "Brave Safe Storage",
              bundleIDs: ["com.brave.Browser.nightly"]),
        .init(key: "edge", name: "Microsoft Edge", path: "Microsoft Edge", safeStorage: "Microsoft Edge Safe Storage",
              bundleIDs: ["com.microsoft.edgemac"]),
        .init(key: "edge-beta", name: "Microsoft Edge Beta", path: "Microsoft Edge Beta", safeStorage: "Microsoft Edge Safe Storage",
              bundleIDs: ["com.microsoft.edgemac.Beta"]),
        .init(key: "edge-dev", name: "Microsoft Edge Dev", path: "Microsoft Edge Dev", safeStorage: "Microsoft Edge Safe Storage",
              bundleIDs: ["com.microsoft.edgemac.Dev"]),
        .init(key: "edge-canary", name: "Microsoft Edge Canary", path: "Microsoft Edge Canary", safeStorage: "Microsoft Edge Safe Storage",
              bundleIDs: ["com.microsoft.edgemac.Canary"]),
        .init(key: "arc", name: "Arc", path: "Arc/User Data", safeStorage: "Arc Safe Storage", bundleIDs: ["company.thebrowser.Browser"]),
        .init(key: "dia", name: "Dia", path: "Dia/User Data", safeStorage: "Dia Safe Storage", bundleIDs: ["company.thebrowser.dia"]),
        .init(key: "helium", name: "Helium", path: "net.imput.helium", safeStorage: "Helium Storage Key", bundleIDs: ["net.imput.helium"]),
        .init(key: "vivaldi", name: "Vivaldi", path: "Vivaldi", safeStorage: "Vivaldi Safe Storage", bundleIDs: ["com.vivaldi.Vivaldi"]),
        .init(key: "vivaldi-snapshot", name: "Vivaldi Snapshot", path: "Vivaldi Snapshot", safeStorage: "Vivaldi Safe Storage",
              bundleIDs: ["com.vivaldi.Vivaldi.snapshot"]),
        .init(key: "opera", name: "Opera", path: "com.operasoftware.Opera", safeStorage: "Opera Safe Storage",
              bundleIDs: ["com.operasoftware.Opera"], flat: true),
        .init(key: "opera-gx", name: "Opera GX", path: "com.operasoftware.OperaGX", safeStorage: "Opera Safe Storage",
              bundleIDs: ["com.operasoftware.OperaGX"], flat: true),
        .init(key: "opera-air", name: "Opera Air", path: "com.operasoftware.OperaAir", safeStorage: "Opera Safe Storage",
              bundleIDs: ["com.operasoftware.OperaAir"], flat: true),
        .init(key: "opera-neon", name: "Opera Neon", path: "com.operasoftware.OperaNeon", safeStorage: "Opera Safe Storage",
              bundleIDs: ["com.operasoftware.OperaNeon"], flat: true),
        .init(key: "comet", name: "Comet", path: "Comet", safeStorage: "Comet Safe Storage", bundleIDs: ["ai.perplexity.comet"]),
        // Also ungoogled-chromium, which uses Chromium's folder, bundle ID and key.
        .init(key: "chromium", name: "Chromium", path: "Chromium", safeStorage: "Chromium Safe Storage", bundleIDs: ["org.chromium.Chromium"]),
        .init(key: "thorium", name: "Thorium", path: "Thorium", safeStorage: "Thorium Safe Storage", bundleIDs: ["org.chromium.Thorium"]),
        // Ardia's Chromium profile; its bookmarks and sidebar live in Ardia's own store.
        .init(key: "ardia", name: "Ardia", path: "com.ardia.browser/Chromium", safeStorage: "Ardia Safe Storage",
              bundleIDs: ["com.ardia.browser"]),
        .init(key: "yandex", name: "Yandex Browser", path: "Yandex/YandexBrowser", safeStorage: "Yandex Safe Storage",
              bundleIDs: ["ru.yandex.desktop.yandex-browser"]),
        .init(key: "whale", name: "Naver Whale", path: "Naver/Whale", safeStorage: "Whale Safe Storage", bundleIDs: ["com.naver.Whale"]),
        .init(key: "island", name: "Island", path: "Island", safeStorage: "Island Safe Storage", bundleIDs: ["io.island.Island"]),
        .init(key: "aside", name: "Aside", path: "Aside", safeStorage: "Aside Safe Storage", bundleIDs: ["at.studio.AsideBrowser"]),
        .init(key: "wavebox", name: "Wavebox", path: "WaveboxApp", safeStorage: "Wavebox Safe Storage", bundleIDs: ["com.bookry.wavebox"]),
        .init(key: "epic", name: "Epic Privacy Browser", path: "HiddenReflex/Epic", safeStorage: "Epic Safe Storage",
              bundleIDs: ["com.hiddenreflex.Epic"]),
        .init(key: "sidekick", name: "Sidekick", path: "Sidekick", safeStorage: "Sidekick Safe Storage", bundleIDs: ["com.pushplaylabs.sidekick"]),
        // Shut down in August 2026; its data may still be on the Mac.
        .init(key: "atlas", name: "ChatGPT Atlas", path: "com.openai.atlas/browser-data/host", safeStorage: "ChatGPT Atlas Safe Storage",
              bundleIDs: ["com.openai.atlas"], profilePrefix: "user-", secretsReadable: false),
    ]

    /// Firefox and its forks: a profiles.ini in their Application Support folder.
    /// (Tor Browser is left out on purpose: see docs/import-browsers.md.)
    static let firefoxBrowsers: [(key: String, name: String, path: String, bundleIDs: [String])] = [
        ("firefox", "Firefox", "Firefox", ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly"]),
        ("zen", "Zen", "zen", ["app.zen-browser.zen"]),
        ("librewolf", "LibreWolf", "librewolf", ["io.gitlab.librewolf-community", "org.librewolf.librewolf"]),
        ("floorp", "Floorp", "Floorp", ["one.ablaze.floorp"]),
        ("waterfox", "Waterfox", "Waterfox", ["net.waterfox.waterfox"]),
        ("mullvad", "Mullvad Browser", "MullvadBrowser", ["net.mullvad.mullvadbrowser"]),
    ]

    /// Safari and Safari Technology Preview: folder in ~/Library, sandbox container (cookies,
    /// settings), the app (Safari is listed even before its folder can be read).
    static let safariBrowsers: [(key: String, name: String, folder: String, container: String, app: String)] = [
        ("safari", "Safari", "Library/Safari", "com.apple.Safari", "/Applications/Safari.app"),
        ("safari-tp", "Safari Technology Preview", "Library/SafariTechnologyPreview", "com.apple.SafariTechnologyPreview",
         "/Applications/Safari Technology Preview.app"),
    ]
    static let safariBundleIDs = ["com.apple.Safari"]

    /// Orion (Kagi): a folder per profile with favourites.plist, history (SQLite) and reading_list.plist.
    static let orionBrowsers: [(key: String, name: String, path: String, bundleIDs: [String])] = [
        ("orion", "Orion", "Orion", ["com.kagi.kagimacOS"]),
        ("orion-rc", "Orion RC", "Orion RC", ["com.kagi.kagimacOS.RC"]),
    ]

    /// DuckDuckGo: sandboxed, so its data is in a container (the website build, then the App Store one).
    static let duckDuckGoBundleIDs = ["com.duckduckgo.macos.browser", "com.duckduckgo.mobile.ios"]

    static func container(_ bundleID: String) -> URL { home.appendingPathComponent("Library/Containers/\(bundleID)") }

    /// Another app's container can only be read with Full Disk Access; without it macOS
    /// would ask ("… would like to access data from other apps"), so Kite checks first:
    /// ~/Library/Safari lists only with Full Disk Access, and never prompts.
    nonisolated(unsafe) static var testNoFullDiskAccess = false
    static var hasFullDiskAccess: Bool {
        if testRoot != nil { return !testNoFullDiskAccess }
        return (try? FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("Library/Safari").path)) != nil
    }

    // MARK: Discovery

    struct Location {
        let key: String, name: String, folder: URL, bundleIDs: [String]
    }

    /// The chooser lists browser folders without opening their profile databases.
    /// The one list of browsers (onboarding, Settings, File ▸ Import From, the new-tab card).
    static var locations: [Location] {
        let fm = FileManager.default
        func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }
        var choices = chromiumBrowsers.map { browser in
            // Arc keeps its sidebar alongside User Data.
            let folder = support.appendingPathComponent(browser.path)
            return Location(key: browser.key, name: browser.name, folder: browser.key == "arc" ? folder.deletingLastPathComponent() : folder,
                            bundleIDs: browser.bundleIDs)
        }.filter { exists($0.folder) }
        choices += firefoxBrowsers.map { Location(key: $0.key, name: $0.name, folder: support.appendingPathComponent($0.path), bundleIDs: $0.bundleIDs) }
            .filter { exists($0.folder) }
        choices += orionBrowsers.map { Location(key: $0.key, name: $0.name, folder: support.appendingPathComponent($0.path), bundleIDs: $0.bundleIDs) }
            .filter { exists($0.folder) }
        // The container folder itself (not its data) shows without Full Disk Access.
        if let folder = duckDuckGoBundleIDs.map(container).first(where: exists) {
            choices.append(Location(key: "duckduckgo", name: "DuckDuckGo", folder: folder, bundleIDs: duckDuckGoBundleIDs))
        }
        for safari in safariBrowsers {
            let folder = home.appendingPathComponent(safari.folder)
            if exists(folder) || (testRoot == nil && fm.fileExists(atPath: safari.app)) {
                choices.append(Location(key: safari.key, name: safari.name, folder: folder, bundleIDs: [safari.container]))
            }
        }
        return choices
    }

    /// Data types offered for a browser before its profiles are read (the chooser's first step).
    static func offersReadingList(_ key: String) -> Bool { key.hasPrefix("safari") || key.hasPrefix("orion") }
    static func offersSpaces(_ key: String) -> Bool { key == "arc" || key == "dia" }

    static func sources(only key: String? = nil) -> [Source] {
        let fm = FileManager.default
        var result: [Source] = []
        for browser in chromiumBrowsers where key == nil || key == browser.key {
            let base = support.appendingPathComponent(browser.path)
            guard fm.fileExists(atPath: base.path) else { continue }
            var names: [String: String] = [:]
            if let data = try? Data(contentsOf: base.appendingPathComponent("Local State")),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let cache = (json["profile"] as? [String: Any])?["info_cache"] as? [String: Any] {
                for (dir, info) in cache { names[dir] = (info as? [String: Any])?["name"] as? String }
            }
            func make(_ id: String, _ profile: String, _ folder: URL, needsAccess: Bool = false) -> Source {
                Source(id: "\(browser.key)/\(id)", browser: browser.name, profile: profile, engine: .chromium, directory: folder,
                       hasBookmarks: true, hasHistory: true, needsAccess: needsAccess, key: browser.key,
                       safeStorage: browser.safeStorage, bundleIDs: browser.bundleIDs)
            }
            guard let listing = try? fm.contentsOfDirectory(atPath: base.path) else {
                result.append(make("Default", "Default", base.appendingPathComponent("Default"), needsAccess: true))
                continue
            }
            var folders: [(id: String, url: URL)] = []
            // Opera 103 and later keep the first profile in Default like Chrome.
            if browser.flat && !listing.contains("Default") { folders.append(("Default", base)) }
            folders += listing.filter {
                $0 == "Default" || $0.hasPrefix("Profile ") || browser.profilePrefix.map($0.hasPrefix) == true
            }.sorted { a, b in
                a == "Default" || (b != "Default" && a.localizedStandardCompare(b) == .orderedAscending)
            }.map { ($0, base.appendingPathComponent($0)) }
            if browser.flat, let side = try? fm.contentsOfDirectory(atPath: base.appendingPathComponent("_side_profiles").path) {
                folders += side.sorted().map { ("side-\($0)", base.appendingPathComponent("_side_profiles/\($0)")) }
            }
            var found: [Source] = []
            for (dir, folder) in folders {
                if key != nil && !inside(folder, base) { continue }
                func has(_ name: String) -> Bool { fm.fileExists(atPath: folder.appendingPathComponent(name).path) }
                let bookmarks = chromiumBookmarkFiles.contains { has($0.plain) || has($0.encrypted) }
                    || (browser.key == "arc" && dir == "Default" && fm.fileExists(atPath: arcSidebarURL.path))
                let history = has("History")
                var source = make(dir, names[dir] ?? (dir == "Default" ? "Default" : dir), folder)
                source.hasBookmarks = bookmarks
                source.hasHistory = history
                source.hasPasswords = browser.secretsReadable && (has("Login Data") || has("Login Data For Account"))
                source.hasCookies = browser.secretsReadable && (has("Network/Cookies") || has("Cookies"))
                source.hasSettings = has("Preferences")
                source.hasSpaces = browser.key == "arc" || (browser.key == "dia" && has(diaSidebarFile))
                guard bookmarks || history || source.hasPasswords || source.hasCookies else { continue }
                found.append(source)
            }
            for index in found.indices { found[index].profileCount = found.count }
            result += found
        }
        for browser in firefoxBrowsers where key == nil || key == browser.key { result += firefoxProfiles(browser, scoped: key != nil) }
        for browser in orionBrowsers where key == nil || key == browser.key { result += orionProfiles(browser) }
        if key == nil || key == "duckduckgo" { result += duckDuckGoProfiles() }
        for safari in safariBrowsers where key == nil || key == safari.key {
            // Full Disk Access needed to read ~/Library/Safari (and Safari Technology Preview's folder).
            let folder = home.appendingPathComponent(safari.folder)
            guard (testRoot == nil && fm.fileExists(atPath: safari.app)) || fm.fileExists(atPath: folder.path) else { continue }
            let readable = (try? Data(contentsOf: folder.appendingPathComponent("Bookmarks.plist"), options: .mappedIfSafe)) != nil
            var source = Source(id: "\(safari.key)/Default", browser: safari.name, profile: "Default", engine: .safari, directory: folder,
                                hasBookmarks: true, hasHistory: true, needsAccess: !readable, key: safari.key,
                                hasPasswords: true, hasCookies: true, hasSettings: true, bundleIDs: [safari.container])
            source.hasReadingList = true
            result.append(source)
        }
        return result
    }

    /// Orion's profiles: "Defaults", then those listed in the `profiles` plist (identifier, name).
    private static func orionProfiles(_ browser: (key: String, name: String, path: String, bundleIDs: [String])) -> [Source] {
        let fm = FileManager.default
        let base = support.appendingPathComponent(browser.path)
        guard fm.fileExists(atPath: base.path) else { return [] }
        var profiles: [(folder: String, name: String)] = [("Defaults", "Default")]
        if let data = try? Data(contentsOf: base.appendingPathComponent("profiles")),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            if let name = (plist["defaults"] as? [String: Any])?["name"] as? String, !name.isEmpty { profiles[0].name = name }
            for profile in plist["profiles"] as? [[String: Any]] ?? [] {
                guard let id = profile["identifier"] as? String, !id.isEmpty, !id.contains("/"), id != "..",
                      !profiles.contains(where: { $0.folder == id }) else { continue }
                profiles.append((id, (profile["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id))
            }
        }
        var found: [Source] = []
        for profile in profiles {
            let folder = base.appendingPathComponent(profile.folder)
            func has(_ name: String) -> Bool { fm.fileExists(atPath: folder.appendingPathComponent(name).path) }
            var source = Source(id: "\(browser.key)/\(profile.folder)", browser: browser.name, profile: profile.name, engine: .orion,
                                directory: folder, hasBookmarks: has("favourites.plist"), hasHistory: has("history"), needsAccess: false,
                                key: browser.key, bundleIDs: browser.bundleIDs)
            // Only the first profile's cookies are in the app's own WebKit store.
            source.hasCookies = profile.folder == "Defaults" && browser.bundleIDs.first.map { fm.fileExists(atPath: orionCookiesFile($0).path) } == true
            source.hasReadingList = has("reading_list.plist")
            guard source.hasBookmarks || source.hasHistory || source.hasCookies || source.hasReadingList else { continue }
            found.append(source)
        }
        for index in found.indices { found[index].profileCount = found.count }
        return found
    }

    static func orionCookiesFile(_ bundleID: String) -> URL { home.appendingPathComponent("Library/HTTPStorages/\(bundleID).binarycookies") }

    /// DuckDuckGo: bookmarks only (its history and passwords are encrypted with keys in its own keychain items).
    /// Without Full Disk Access nothing inside the container is touched: the source asks for it.
    private static func duckDuckGoProfiles() -> [Source] {
        let fm = FileManager.default
        let installed = duckDuckGoBundleIDs.filter { fm.fileExists(atPath: container($0).path) }
        guard !installed.isEmpty else { return [] }
        let access = hasFullDiskAccess
        var found: [Source] = []
        for id in installed {
            let folder = container(id).appendingPathComponent("Data/Library/Application Support")
            guard !access || fm.fileExists(atPath: folder.appendingPathComponent("Bookmarks.sqlite").path) else { continue }
            found.append(Source(id: "duckduckgo/\(id)", browser: "DuckDuckGo", profile: id.hasSuffix(".ios") ? "App Store" : "Default",
                                engine: .duckduckgo, directory: folder, hasBookmarks: true, hasHistory: false, needsAccess: !access,
                                key: "duckduckgo", bundleIDs: duckDuckGoBundleIDs))
        }
        for index in found.indices { found[index].profileCount = found.count }
        return found
    }

    private static func inside(_ url: URL, _ root: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        return path == base || path.hasPrefix(base + "/")
    }

    private static func firefoxProfiles(_ browser: (key: String, name: String, path: String, bundleIDs: [String]), scoped: Bool) -> [Source] {
        let base = support.appendingPathComponent(browser.path)
        guard let ini = try? String(contentsOf: base.appendingPathComponent("profiles.ini"), encoding: .utf8) else { return [] }
        let fm = FileManager.default
        var result: [Source] = []
        var name: String?
        var path: String?
        var relative = true
        var isDefault = false
        var defaults = Set<String>()
        func flush() {
            defer { name = nil; path = nil; relative = true; isDefault = false }
            guard let path else { return }
            if isDefault { defaults.insert(path) }
            let folder = relative ? base.appendingPathComponent(path) : URL(fileURLWithPath: path)
            if scoped && !inside(folder, base) { return }
            guard fm.fileExists(atPath: folder.appendingPathComponent("places.sqlite").path) else { return }
            let profile = name ?? folder.lastPathComponent
            // Developer Edition, Nightly, Beta and ESR share Firefox's folder, each with its own profiles.
            var title = browser.name
            let lower = profile.lowercased()
            if browser.key == "firefox", lower.contains("dev-edition") { title = "Firefox Developer Edition" }
            if browser.key == "firefox", lower.contains("nightly") { title = "Firefox Nightly" }
            if browser.key == "firefox", lower.contains("default-beta") { title = "Firefox Beta" }
            if browser.key == "firefox", lower.contains("default-esr") { title = "Firefox ESR" }
            func has(_ file: String) -> Bool { fm.fileExists(atPath: folder.appendingPathComponent(file).path) }
            result.append(Source(id: "\(browser.key)/\(folder.lastPathComponent)", browser: title, profile: profile,
                                 engine: .firefox, directory: folder, hasBookmarks: true, hasHistory: true, needsAccess: false,
                                 key: browser.key, hasPasswords: has("logins.json"), hasCookies: has("cookies.sqlite"),
                                 hasSettings: has("prefs.js"), bundleIDs: browser.bundleIDs))
        }
        for line in ini.components(separatedBy: .newlines) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("[") { flush() }
            else if text.hasPrefix("Name=") { name = String(text.dropFirst(5)) }
            else if text.hasPrefix("Path=") { path = String(text.dropFirst(5)) }
            else if text.hasPrefix("IsRelative=") { relative = text.hasSuffix("1") }
            else if text == "Default=1" { isDefault = true }
        }
        flush()
        // The default profile first (profiles.ini lists them in any order).
        let defaultFolders = Set(defaults.map { (base.appendingPathComponent($0).lastPathComponent) })
        result = result.filter { defaultFolders.contains($0.directory.lastPathComponent) }
            + result.filter { !defaultFolders.contains($0.directory.lastPathComponent) }
        // Profiles of the same browser name (Firefox vs. Developer Edition) are counted separately.
        let groups = Dictionary(grouping: result.indices, by: { result[$0].browser })
        for (_, indices) in groups { for index in indices { result[index].profileCount = indices.count } }
        return result
    }

    // MARK: Counting (assistant, dry run): read-only, nothing decrypted, no Keychain

    struct Counts {
        var bookmarks = 0, history = 0, passwords = 0, cookies = 0, readingList = 0
        var needsPrimaryPassword = false
    }

    static func counts(_ source: Source, passwords: Bool = true, safariCookies: Bool = true) -> Counts {
        var counts = Counts()
        if let read = try? readBookmarks(source) {
            counts.bookmarks = read.count
            counts.readingList = read.readingList.count
        }
        let now = Date().timeIntervalSince1970
        switch source.engine {
        case .chromium:
            counts.history = count(source.directory.appendingPathComponent("History"),
                                   "SELECT COUNT(*) FROM urls WHERE hidden = 0 AND (url LIKE 'http:%' OR url LIKE 'https:%')")
            if let cookies = chromiumCookiesFile(source) {
                let micros = Int64((now + 11_644_473_600) * 1_000_000)
                counts.cookies = count(cookies, "SELECT COUNT(*) FROM cookies WHERE expires_utc = 0 OR expires_utc > \(micros)")
            }
            if passwords {
                for file in ["Login Data", "Login Data For Account"] {
                    counts.passwords += count(source.directory.appendingPathComponent(file),
                                              "SELECT COUNT(*) FROM logins WHERE blacklisted_by_user = 0 AND length(password_value) > 0")
                }
            }
        case .firefox:
            counts.history = count(source.directory.appendingPathComponent("places.sqlite"),
                                   "SELECT COUNT(*) FROM moz_places WHERE visit_count > 0 AND hidden = 0 AND (url LIKE 'http:%' OR url LIKE 'https:%')")
            counts.cookies = count(source.directory.appendingPathComponent("cookies.sqlite"),
                                   "SELECT COUNT(*) FROM moz_cookies WHERE originAttributes = ''")
            if passwords {
                if let data = try? Data(contentsOf: source.directory.appendingPathComponent("logins.json")),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    counts.passwords = (json["logins"] as? [Any])?.count ?? 0
                }
                if counts.passwords > 0 { counts.needsPrimaryPassword = firefoxPrimaryPasswordState(source) == .required }
            }
        case .safari:
            guard !source.needsAccess else { break }
            counts.history = count(source.directory.appendingPathComponent("History.db"), "SELECT COUNT(*) FROM history_items")
            // Only with Full Disk Access (checked above): no "access data from other apps" prompt.
            if safariCookies, let data = try? Data(contentsOf: safariCookiesFile(source), options: .mappedIfSafe) {
                counts.cookies = (try? parseBinaryCookies(data).filter { !$0.expired }.count) ?? 0
            }
        case .orion:
            counts.history = count(source.directory.appendingPathComponent("history"), "SELECT COUNT(*) FROM history_items")
            if source.hasCookies, let id = source.bundleIDs.first,
               let data = try? Data(contentsOf: orionCookiesFile(id), options: .mappedIfSafe) {
                counts.cookies = (try? parseBinaryCookies(data).filter { !$0.expired }.count) ?? 0
            }
        case .duckduckgo:
            break
        }
        return counts
    }

    /// COUNT(*) on the live file, opened read-only and immutable (no copy, no lock).
    private static func count(_ file: URL, _ sql: String) -> Int {
        guard FileManager.default.fileExists(atPath: file.path), let db = try? ImportDB(immutable: file) else { return 0 }
        return Int(db.scalar(sql))
    }

    // MARK: Import (settings page: one profile, bookmarks and history)

    struct Outcome { var bookmarks = 0; var history = 0; var readingList = 0; var error: String? }

    /// Reads off the main thread, then merges into the stores on main.
    @MainActor
    static func run(sourceID: String, bookmarks: Bool, history: Bool, completion: @escaping @MainActor (Outcome) -> Void) {
        let historyURL = AppPaths.support.appendingPathComponent("History.sqlite")
        DispatchQueue.global(qos: .userInitiated).async {
            // Discovery reads other browsers' files: off the main thread too.
            guard let source = sources().first(where: { $0.id == sourceID }) else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { completion(Outcome(error: "That browser profile wasn’t found.")) }
                }
                return
            }
            var outcome = Outcome()
            var read: Bookmarks?
            do {
                if bookmarks { read = try readBookmarks(source) }
                if history {
                    let writer = HistoryWriter(file: historyURL)
                    try streamHistory(source) { outcome.history += writer.write($0) }
                }
            } catch {
                outcome.error = message(for: error, source: source)
            }
            let result = outcome
            let box = UncheckedBox(read)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    var result = result
                    if let read = box.value {
                        result.bookmarks = merge(read, into: "Imported from \(source.displayName)")
                        for (url, title) in read.readingList { ReadingList.shared.add(url: url, title: title) }
                        result.readingList = read.readingList.count
                    }
                    completion(result)
                }
            }
        }
    }

    /// macOS 27 lets only a browser itself and apps with Full Disk Access read its data
    /// folder (Chrome, Edge, Brave, Firefox…), and never asks: the user has to turn it on.
    static func fullDiskAccessHint(_ browser: String) -> String {
        "macOS lets only \(browser) itself and apps with Full Disk Access read its data. Turn on Kite in System Settings ▸ Privacy & Security ▸ Full Disk Access, then import again. Or export your bookmarks from \(browser) as an HTML file and import that file."
    }

    static func message(for error: Error, source: Source) -> String {
        switch error {
        case Failure.noAccess:
            return source.engine == .safari
                ? "Kite needs Full Disk Access to read Safari’s data. Open System Settings ▸ Privacy & Security ▸ Full Disk Access, turn on Kite, then try again."
                : fullDiskAccessHint(source.browser)
        case Failure.message(let text):
            return text
        default:
            return "\(source.browser)’s data couldn’t be read."
        }
    }

    // MARK: Merge into Kite

    /// Adds the bookmarks Kite doesn't have yet (by URL), keeping their folders.
    /// Returns the number of bookmarks added.
    @MainActor
    static func merge(_ imported: Bookmarks, into title: String) -> Int {
        let store = BookmarkStore.shared
        var seen = Set<String>()
        func node(_ item: Item) -> BookmarkStore.Node? {
            switch item {
            case .link(let title, let url):
                guard isAllowedURL(url), !store.isBookmarked(url), seen.insert(url.absoluteString).inserted else { return nil }
                return BookmarkStore.Node(title: title.isEmpty ? (url.host ?? url.absoluteString) : title, url: url)
            case .folder(let folder):
                let children = folder.children.compactMap(node)
                return children.isEmpty ? nil : BookmarkStore.Node(title: folder.title, url: nil, children: children)
            }
        }
        func count(_ nodes: [BookmarkStore.Node]) -> Int {
            nodes.reduce(0) { $0 + ($1.isFolder ? count($1.children ?? []) : 1) }
        }
        let bar = imported.bar.compactMap(node)
        let others = imported.others.compactMap { node(.folder($0)) }
        let added = count(bar) + count(others)
        guard added > 0 else { return 0 }
        if store.bar.children?.isEmpty ?? true {
            // Empty bar: the other browser's bar becomes ours (Chrome's behavior).
            store.bar.children = bar
            if !others.isEmpty {
                store.other.children = (store.other.children ?? []) + [BookmarkStore.Node(title: title, url: nil, children: others)]
            }
        } else {
            store.bar.children = (store.bar.children ?? []) + [BookmarkStore.Node(title: title, url: nil, children: bar + others)]
        }
        store.rename(store.bar, title: store.bar.title, url: nil)   // saves, reindexes and notifies observers
        return added
    }

    // MARK: Readers

    /// Folder nesting deeper than this is dropped (cycles, corrupt or hostile files).
    static let maxFolderDepth = 64

    static func readBookmarks(_ source: Source) throws -> Bookmarks {
        switch source.engine {
        case .chromium:
            if source.isArc, let arc = try? readArcSidebar(), arc.count > 0 { return arc }
            return try readChromiumBookmarks(source)
        case .firefox: return try readFirefoxBookmarks(source.directory)
        case .safari: return try readSafariBookmarks(source.directory.appendingPathComponent("Bookmarks.plist"))
        case .orion: return try readOrionBookmarks(source.directory)
        case .duckduckgo:
            guard !source.needsAccess else { throw Failure.noAccess }
            return try readDuckDuckGoBookmarks(source.directory.appendingPathComponent("Bookmarks.sqlite"))
        }
    }

    /// Calls `body` with batches of visits (newest first), at most 100 000 per profile.
    static func streamHistory(_ source: Source, batch: Int = 2000, _ body: ([Visit]) -> Void) throws {
        let file: URL, sql: String
        switch source.engine {
        case .chromium:
            // µs since 1601-01-01
            file = source.directory.appendingPathComponent("History")
            sql = """
                SELECT url, title, visit_count, last_visit_time / 1000000.0 - 11644473600 FROM urls
                WHERE hidden = 0 ORDER BY last_visit_time DESC LIMIT 100000
                """
        case .firefox:
            file = source.directory.appendingPathComponent("places.sqlite")
            sql = """
                SELECT url, IFNULL(title, ''), visit_count, last_visit_date / 1000000.0 FROM moz_places
                WHERE visit_count > 0 AND hidden = 0 AND last_visit_date IS NOT NULL
                ORDER BY last_visit_date DESC LIMIT 100000
                """
        case .safari:
            // Seconds since 2001-01-01
            file = source.directory.appendingPathComponent("History.db")
            sql = """
                SELECT i.url, IFNULL((SELECT title FROM history_visits WHERE history_item = i.id ORDER BY visit_time DESC LIMIT 1), ''),
                       i.visit_count, MAX(v.visit_time) + 978307200 FROM history_items i
                JOIN history_visits v ON v.history_item = i.id GROUP BY i.id ORDER BY 4 DESC LIMIT 100000
                """
        case .orion:
            file = source.directory.appendingPathComponent("history")
            return try streamOrionHistory(file, batch: batch, body)
        case .duckduckgo:
            throw Failure.message("DuckDuckGo encrypts its history, so Kite can’t read it.")
        }
        try stream(try ImportDB(copyOf: file), sql, batch: batch, body)
    }

    /// Rows of (url, title, visit count, unix seconds) in batches; only http(s) pages.
    static func stream(_ db: ImportDB, _ sql: String, batch: Int, _ body: ([Visit]) -> Void) throws {
        var visits: [Visit] = []
        visits.reserveCapacity(batch)
        try db.each(sql) { row in
            let url = row.text(0)
            guard url.hasPrefix("http://") || url.hasPrefix("https://") else { return true }
            visits.append(Visit(url: url, title: row.text(1), count: Int(max(1, row.int(2))), last: row.double(3)))
            if visits.count >= batch { body(visits); visits.removeAll(keepingCapacity: true) }
            return true
        }
        if !visits.isEmpty { body(visits) }
    }

    /// BookmarkStore's rule (no javascript:/vbscript:, which would run with the
    /// kite:// bridge when clicked from Kite's own pages), usable off the main thread.
    static func isAllowedURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        return !scheme.isEmpty && scheme != "javascript" && scheme != "vbscript"
    }

    static func readData(_ url: URL) throws -> Data {
        do { return try Data(contentsOf: url) } catch {
            let code = (error as NSError).code
            if code == NSFileReadNoPermissionError || (error as NSError).underlyingErrors.contains(where: { ($0 as NSError).code == Int(EPERM) }) {
                throw Failure.noAccess
            }
            if !FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) { throw Failure.unreadable }
            throw FileManager.default.isReadableFile(atPath: url.path) ? Failure.unreadable : Failure.noAccess
        }
    }

    /// Chrome keeps a signed-in Google account's bookmarks apart from this device's own
    /// (`AccountBookmarks`; Chrome's new sign-in saves bookmarks there, not in `Bookmarks`),
    /// and since Chrome 15x also encrypted copies of both ("v11", a key that isn't the Safe
    /// Storage one). Chrome 158 still writes the plain files next to the encrypted ones;
    /// a profile with only encrypted ones is reported (export an HTML file instead).
    static let chromiumBookmarkFiles = [(plain: "AccountBookmarks", encrypted: "EncryptedAccountBookmarks2"),
                                        (plain: "Bookmarks", encrypted: "EncryptedBookmarks2")]

    private static func readChromiumBookmarks(_ source: Source) throws -> Bookmarks {
        var parts: [Bookmarks] = []
        var encryptedOnly = false
        var failure: Error?
        for file in chromiumBookmarkFiles {
            do {
                if let data = try readIfPresent(source.directory.appendingPathComponent(file.plain)) {
                    parts.append(try parseChromiumBookmarks(data))
                    continue
                }
                if FileManager.default.fileExists(atPath: source.directory.appendingPathComponent(file.encrypted).path) {
                    encryptedOnly = true
                }
            } catch {
                failure = failure ?? error
            }
        }
        if parts.isEmpty, let failure { throw failure }
        if parts.isEmpty, encryptedOnly {
            throw Failure.message("\(source.browser) keeps its bookmarks encrypted, so Kite can’t read them. In \(source.browser), open the Bookmark Manager, choose Export bookmarks, then import that HTML file.")
        }
        // Account bookmarks first (what Chrome shows first); folders of the same name become one.
        var result = Bookmarks()
        for part in parts {
            result.bar += part.bar
            for folder in part.others {
                if let index = result.others.firstIndex(where: { $0.title == folder.title }) {
                    result.others[index].children += folder.children
                } else {
                    result.others.append(folder)
                }
            }
        }
        return result
    }

    /// The file's contents, nil when it doesn't exist; other failures (no access) are thrown.
    static func readIfPresent(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) } catch {
            let error = error as NSError
            if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoSuchFileError { return nil }
            if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOENT) { return nil }
            return try readData(url)
        }
    }

    /// Visits per site (registrable domain) in the source's history, read-only; empty if unreadable.
    static func siteVisits(_ source: Source) -> [String: Int] {
        let file: URL, sql: String
        switch source.engine {
        case .chromium:
            file = source.directory.appendingPathComponent("History")
            sql = "SELECT url, visit_count FROM urls WHERE visit_count > 0 ORDER BY visit_count DESC LIMIT 50000"
        case .firefox:
            file = source.directory.appendingPathComponent("places.sqlite")
            sql = "SELECT url, visit_count FROM moz_places WHERE visit_count > 0 ORDER BY visit_count DESC LIMIT 50000"
        case .safari:
            file = source.directory.appendingPathComponent("History.db")
            sql = "SELECT url, visit_count FROM history_items WHERE visit_count > 0 ORDER BY visit_count DESC LIMIT 50000"
        case .orion:
            file = source.directory.appendingPathComponent("history")
            sql = "SELECT url, visit_count FROM history_items WHERE visit_count > 0 ORDER BY visit_count DESC LIMIT 50000"
        case .duckduckgo:
            return [:]
        }
        guard let db = try? ImportDB(immutable: file) else { return [:] }
        var visits: [String: Int] = [:]
        try? db.each(sql) { row in
            if let host = URL(string: row.text(0))?.host?.lowercased(), !host.isEmpty {
                visits[SiteOrigin.registrable(host), default: 0] += Int(max(0, row.int(1)))
            }
            return true
        }
        return visits
    }

    /// Chromium keeps the icons it showed in `Favicons`: imported bookmarks get the same
    /// icons right away (bookmarks bar, favorites) instead of when first visited.
    /// Sites Kite already has an icon for are left alone.
    static func importFavicons(_ source: Source, for bookmarks: Bookmarks) {
        guard source.engine == .chromium else { return }
        var hosts = Set(bookmarks.links.compactMap { link -> String? in
            guard ["http", "https"].contains(link.url.scheme?.lowercased() ?? "") else { return nil }
            return link.url.host?.lowercased()
        })
        hosts = hosts.filter { !FaviconStore.hasStoredIcon(host: $0) }
        let file = source.directory.appendingPathComponent("Favicons")
        guard !hosts.isEmpty, (try? readIfPresent(file)) != nil, let db = try? ImportDB(copyOf: file) else { return }
        // Per page, every stored size; the one closest to 32 px wins.
        var best: [String: (distance: Int, data: Data)] = [:]
        try? db.each("""
            SELECT m.page_url, b.width, b.image_data FROM icon_mapping m
            JOIN favicon_bitmaps b ON b.icon_id = m.icon_id WHERE length(b.image_data) > 0
            """) { row in
            guard let host = URL(string: row.text(0))?.host?.lowercased(), hosts.contains(host) else { return true }
            let distance = abs(Int(row.int(1)) - 32) + (row.int(1) < 32 ? 16 : 0)   // prefer sharper over smaller
            if best[host].map({ distance < $0.distance }) ?? true { best[host] = (distance, row.blob(2)) }
            return true
        }
        var stored = 0
        for (host, icon) in best where FaviconStore.storeImported(icon.data, host: host) { stored += 1 }
        if stored > 0 { DispatchQueue.main.async { MainActor.assumeIsolated { FaviconStore.shared.iconsImported() } } }
    }

    private static func parseChromiumBookmarks(_ data: Data) throws -> Bookmarks {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let roots = json["roots"] as? [String: Any] else { throw Failure.unreadable }
        func items(_ node: [String: Any], depth: Int = 0) -> [Item] {
            guard depth < maxFolderDepth else { return [] }
            return (node["children"] as? [[String: Any]] ?? []).compactMap { child in
                let name = child["name"] as? String ?? ""
                if child["type"] as? String == "folder" { return .folder(Folder(title: name, children: items(child, depth: depth + 1))) }
                guard let text = child["url"] as? String, let url = URL(string: text), isAllowedURL(url) else { return nil }
                return .link(title: name, url: url)
            }
        }
        var result = Bookmarks()
        if let bar = roots["bookmark_bar"] as? [String: Any] { result.bar = items(bar) }
        for (key, title) in [("other", "Other bookmarks"), ("synced", "Mobile bookmarks")] {
            if let root = roots[key] as? [String: Any] {
                let children = items(root)
                if !children.isEmpty { result.others.append(Folder(title: title, children: children)) }
            }
        }
        return result
    }

    static var arcSidebarURL: URL { support.appendingPathComponent("Arc/StorableSidebar.json") }

    /// Arc's sidebar: favorites, and per space its pinned tabs (folders kept).
    struct ArcSidebar {
        struct Space { var title: String; var icon: String?; var pinned: [Item] }
        var favorites: [(title: String, url: URL)] = []
        var spaces: [Space] = []
    }

    /// Arc keeps its pinned tabs and favorites in StorableSidebar.json, one container per space.
    static func readArcSpaces() throws -> ArcSidebar {
        let data = try readData(arcSidebarURL)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let containers = (json["sidebar"] as? [String: Any])?["containers"] as? [[String: Any]],
              let main = containers.first(where: { $0["spaces"] != nil }) else { throw Failure.unreadable }
        func objects(_ list: Any?) -> [[String: Any]] { (list as? [Any] ?? []).compactMap { $0 as? [String: Any] } }
        var byID: [String: [String: Any]] = [:]
        for item in objects(main["items"]) { if let id = item["id"] as? String { byID[id] = item } }
        // Ids reference each other: a cycle or a very deep chain must not recurse forever.
        var visiting = Set<String>()
        func build(_ id: String, depth: Int = 0) -> Item? {
            guard depth < maxFolderDepth, let item = byID[id], visiting.insert(id).inserted else { return nil }
            defer { visiting.remove(id) }
            let data = item["data"] as? [String: Any] ?? [:]
            if let tab = data["tab"] as? [String: Any], let text = tab["savedURL"] as? String, let url = URL(string: text),
               isAllowedURL(url) {
                let title = (item["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (tab["savedTitle"] as? String ?? "")
                return .link(title: title, url: url)
            }
            let children = (item["childrenIds"] as? [String] ?? []).compactMap { build($0, depth: depth + 1) }
            return .folder(Folder(title: item["title"] as? String ?? "Folder", children: children))
        }
        var result = ArcSidebar()
        for id in (main["topAppsContainerIDs"] as? [Any] ?? []).compactMap({ $0 as? String }) {
            guard case .folder(let folder)? = build(id) else { continue }
            func flatten(_ items: [Item]) {
                for item in items {
                    switch item {
                    case .link(let title, let url): result.favorites.append((title, url))
                    case .folder(let folder): flatten(folder.children)
                    }
                }
            }
            flatten(folder.children)
        }
        for space in objects(main["spaces"]) {
            let ids = space["containerIDs"] as? [Any] ?? []
            // ["unpinned", <id>, "pinned", <id>]
            guard let index = ids.firstIndex(where: { ($0 as? String) == "pinned" }), index + 1 < ids.count,
                  let pinnedID = ids[index + 1] as? String, case .folder(let pinned)? = build(pinnedID) else { continue }
            let title = (space["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Space"
            let icon = ((space["customInfo"] as? [String: Any])?["iconType"] as? [String: Any])?["emoji_v2"] as? String
            result.spaces.append(.init(title: title, icon: icon, pinned: pinned.children))
        }
        return result
    }

    /// The sidebar as bookmarks: a Favorites folder and one folder per space.
    private static func readArcSidebar() throws -> Bookmarks {
        let sidebar = try readArcSpaces()
        var result = Bookmarks()
        if !sidebar.favorites.isEmpty {
            result.bar.append(.folder(Folder(title: "Favorites", children: sidebar.favorites.map { .link(title: $0.title, url: $0.url) })))
        }
        for space in sidebar.spaces where !space.pinned.isEmpty {
            result.bar.append(.folder(Folder(title: space.title, children: space.pinned)))
        }
        return result
    }

    private static func readSafariBookmarks(_ file: URL) throws -> Bookmarks {
        let data = try readData(file)
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw Failure.unreadable
        }
        func items(_ node: [String: Any], depth: Int = 0) -> [Item] {
            guard depth < maxFolderDepth else { return [] }
            return (node["Children"] as? [[String: Any]] ?? []).compactMap { child in
                switch child["WebBookmarkType"] as? String {
                case "WebBookmarkTypeList":
                    return .folder(Folder(title: child["Title"] as? String ?? "Folder", children: items(child, depth: depth + 1)))
                case "WebBookmarkTypeLeaf":
                    guard let text = child["URLString"] as? String, let url = URL(string: text), isAllowedURL(url) else { return nil }
                    let title = (child["URIDictionary"] as? [String: Any])?["title"] as? String ?? ""
                    return .link(title: title, url: url)
                default: return nil
                }
            }
        }
        var result = Bookmarks()
        for root in plist["Children"] as? [[String: Any]] ?? [] {
            switch root["Title"] as? String {
            case "BookmarksBar": result.bar = items(root)
            case "BookmarksMenu":
                let children = items(root)
                if !children.isEmpty { result.others.append(Folder(title: "Bookmarks Menu", children: children)) }
            case "com.apple.ReadingList":
                for case .link(let title, let url) in items(root) { result.readingList.append((url, title)) }
            default:
                if root["WebBookmarkType"] as? String == "WebBookmarkTypeLeaf" || root["Children"] != nil {
                    let children = items(root)
                    if !children.isEmpty { result.others.append(Folder(title: root["Title"] as? String ?? "Bookmarks", children: children)) }
                }
            }
        }
        return result
    }

    private static func readFirefoxBookmarks(_ folder: URL) throws -> Bookmarks {
        let db = try ImportDB(copyOf: folder.appendingPathComponent("places.sqlite"))
        struct Row { var id: Int64; var type: Int64; var parent: Int64; var title: String; var url: String; var guid: String }
        var rows: [Row] = []
        try db.each("""
            SELECT b.id, b.type, b.parent, IFNULL(b.title, ''), IFNULL(p.url, ''), IFNULL(b.guid, '') FROM moz_bookmarks b
            LEFT JOIN moz_places p ON b.fk = p.id ORDER BY b.parent, b.position
            """) { row in
            rows.append(Row(id: row.int(0), type: row.int(1), parent: row.int(2), title: row.text(3), url: row.text(4), guid: row.text(5)))
            return true
        }
        let children = Dictionary(grouping: rows, by: \.parent)
        // A corrupt database can make a folder its own ancestor: depth-limited.
        func items(_ parent: Int64, depth: Int = 0) -> [Item] {
            guard depth < maxFolderDepth else { return [] }
            return (children[parent] ?? []).compactMap { row in
                if row.type == 2 { return .folder(Folder(title: row.title, children: items(row.id, depth: depth + 1))) }
                guard row.type == 1, let url = URL(string: row.url), url.scheme == "http" || url.scheme == "https" || url.scheme == "file" else {
                    return nil
                }
                return .link(title: row.title, url: url)
            }
        }
        var result = Bookmarks()
        for row in rows {
            switch row.guid {
            case "toolbar_____": result.bar = items(row.id)
            case "menu________":
                let list = items(row.id)
                if !list.isEmpty { result.others.append(Folder(title: "Bookmarks Menu", children: list)) }
            case "unfiled_____":
                let list = items(row.id)
                if !list.isEmpty { result.others.append(Folder(title: "Other Bookmarks", children: list)) }
            case "mobile______":
                let list = items(row.id)
                if !list.isEmpty { result.others.append(Folder(title: "Mobile Bookmarks", children: list)) }
            default: break
            }
        }
        return result
    }

    // MARK: SQLite

    /// Copies a (possibly locked) database and its WAL into a fresh temporary folder.
    static func copyDatabase(_ file: URL) throws -> URL {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("KiteImport-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = folder.appendingPathComponent(file.lastPathComponent)
        do { try fm.copyItem(at: file, to: target) } catch {
            try? fm.removeItem(at: folder)
            let code = (error as NSError).code
            if code == NSFileReadNoSuchFileError || code == NSFileNoSuchFileError { throw Failure.unreadable }
            throw Failure.noAccess
        }
        for suffix in ["-wal", "-journal"] {
            let side = URL(fileURLWithPath: file.path + suffix)
            if fm.fileExists(atPath: side.path) { try? fm.copyItem(at: side, to: URL(fileURLWithPath: target.path + suffix)) }
        }
        return target
    }
}

/// One connection to Kite's History.sqlite for a whole import: visits are merged
/// by URL (the higher count and the later time win), in short transactions so
/// HistoryStore's own connection only ever waits for one batch.
final class HistoryWriter {
    private var db: OpaquePointer?
    private var insert: OpaquePointer?

    init(file: URL) {
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            sqlite3_close(db); db = nil; return
        }
        sqlite3_busy_timeout(db, 3000)
        sqlite3_exec(db, "PRAGMA journal_mode=WAL", nil, nil, nil)
        _ = HistorySchema.prepare(db)
        sqlite3_prepare_v2(db, """
            INSERT INTO visits(url, host, title, count, last) VALUES(?1, ?2, ?3, ?4, ?5)
            ON CONFLICT(url) DO UPDATE SET count = max(count, excluded.count), last = max(last, excluded.last),
            older = max(coalesce(older, last), excluded.last),
            title = CASE WHEN title = '' THEN excluded.title ELSE title END
            """, -1, &insert, nil)
    }

    deinit {
        sqlite3_finalize(insert)
        sqlite3_close(db)
    }

    /// Returns the number of visits written (new or merged).
    func write(_ visits: [Visit]) -> Int {
        guard db != nil, insert != nil, !visits.isEmpty else { return 0 }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let now = Date().timeIntervalSince1970
        var merged = 0
        for start in stride(from: 0, to: visits.count, by: 1000) {
            sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil)
            for visit in visits[start..<min(start + 1000, visits.count)] {
                guard let components = URLComponents(string: visit.url), let url = HistorySchema.address(components) else { continue }
                sqlite3_bind_text(insert, 1, url, -1, transient)
                sqlite3_bind_text(insert, 2, components.host?.lowercased() ?? "", -1, transient)
                sqlite3_bind_text(insert, 3, visit.title, -1, transient)
                sqlite3_bind_int(insert, 4, Int32(min(visit.count, Int(Int32.max))))
                sqlite3_bind_double(insert, 5, min(max(visit.last, 0), now))
                if sqlite3_step(insert) == SQLITE_DONE { merged += 1 }
                sqlite3_reset(insert)
            }
            sqlite3_exec(db, "COMMIT;", nil, nil, nil)
        }
        return merged
    }

    typealias Visit = BrowserImport.Visit
}

/// A read-only view of another browser's SQLite database: a private copy (import)
/// or the live file opened immutable (counting). The copy is deleted on deinit.
final class ImportDB {
    private var db: OpaquePointer?
    private var tempFolder: URL?

    /// For importing: copies the file (and its WAL) first, so a running browser's
    /// lock or unflushed WAL doesn't matter.
    init(copyOf file: URL) throws {
        let temp = try BrowserImport.copyDatabase(file)
        tempFolder = temp.deletingLastPathComponent()
        guard sqlite3_open_v2(temp.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(db); db = nil
            try? FileManager.default.removeItem(at: temp.deletingLastPathComponent())
            throw BrowserImport.Failure.unreadable
        }
        sqlite3_busy_timeout(db, 1000)
    }

    /// A file Kite wrote itself into a temporary folder of its own (a decrypted copy):
    /// opened read-only, the folder deleted on deinit.
    init(owning file: URL) throws {
        tempFolder = file.deletingLastPathComponent()
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db); db = nil
            throw BrowserImport.Failure.unreadable
        }
    }

    /// For counting: the original file, read-only and immutable (SQLite takes no
    /// locks and never creates a journal or -shm file next to it).
    init(immutable file: URL) throws {
        guard let base = URL(string: URL(fileURLWithPath: file.path).absoluteString),
              sqlite3_open_v2(base.absoluteString + "?immutable=1", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            sqlite3_close(db); db = nil
            throw BrowserImport.Failure.unreadable
        }
    }

    deinit {
        sqlite3_close(db)
        if let tempFolder { try? FileManager.default.removeItem(at: tempFolder) }
    }

    struct Row {
        fileprivate let statement: OpaquePointer?
        func text(_ i: Int32) -> String { sqlite3_column_text(statement, i).map { String(cString: $0) } ?? "" }
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(statement, i) }
        func double(_ i: Int32) -> Double { sqlite3_column_double(statement, i) }
        func blob(_ i: Int32) -> Data {
            let count = Int(sqlite3_column_bytes(statement, i))
            guard count > 0, let bytes = sqlite3_column_blob(statement, i) else { return Data() }
            return Data(bytes: bytes, count: count)
        }
        func isNull(_ i: Int32) -> Bool { sqlite3_column_type(statement, i) == SQLITE_NULL }
        /// A column by name (case-insensitive), for `SELECT *` over tables whose columns vary.
        func index(_ name: String) -> Int32? {
            (0..<sqlite3_column_count(statement)).first {
                sqlite3_column_name(statement, $0).map { String(cString: $0).caseInsensitiveCompare(name) == .orderedSame } ?? false
            }
        }
        func text(_ name: String) -> String? { index(name).flatMap { isNull($0) ? nil : text($0) } }
        func int(_ name: String) -> Int64? { index(name).flatMap { isNull($0) ? nil : int($0) } }
    }

    /// Runs a query; `row` returns false to stop early.
    func each(_ sql: String, _ row: (Row) throws -> Bool) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            throw BrowserImport.Failure.unreadable
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if try !row(Row(statement: statement)) { break }
        }
    }

    func scalar(_ sql: String) -> Int64 {
        var value: Int64 = 0
        try? each(sql) { value = $0.int(0); return false }
        return value
    }

    func columns(_ table: String) -> Set<String> {
        var names = Set<String>()
        try? each("PRAGMA table_info(\(table))") { names.insert($0.text(1)); return true }
        return names
    }
}
