import AppKit
import WebKit

/// What the assistant can bring over.
enum ImportDataType: String, CaseIterable {
    case bookmarks, history, passwords, cookies, settings, readingList, spaces
    /// localStorage of the sites whose sign-in (cookies) came from that browser; runs with `.cookies`.
    case siteData

    var title: String {
        switch self {
        case .bookmarks: "Bookmarks"
        case .history: "History"
        case .passwords: "Passwords"
        case .cookies: "Signed-in accounts (cookies)"
        case .settings: "Settings"
        case .readingList: "Reading list"
        case .spaces: "Spaces & pinned tabs"
        case .siteData: "Site data of signed-in sites"
        }
    }

    func count(_ n: Int) -> String {
        let number = n.formatted()
        switch self {
        case .bookmarks: return n == 1 ? "1 bookmark" : "\(number) bookmarks"
        case .history: return n == 1 ? "1 page of history" : "\(number) pages of history"
        case .passwords: return n == 1 ? "1 password" : "\(number) passwords"
        case .cookies: return n == 1 ? "1 sign-in cookie" : "\(number) sign-in cookies"
        case .settings: return n == 1 ? "1 setting" : "\(number) settings"
        case .readingList: return n == 1 ? "1 reading list item" : "\(number) reading list items"
        case .spaces: return n == 1 ? "1 pinned tab" : "\(number) pinned tabs and favorites"
        case .siteData: return n == 1 ? "saved data of 1 site" : "saved data of \(number) sites"
        }
    }
}

/// One "Import Everything" run: every selected profile, one after the other, on
/// a background queue. Bookmarks, reading list, Arc spaces, cookies and the final
/// password merge are handed to the main thread in batches (their stores live
/// there); history is merged through its own SQLite connection. Passwords are
/// collected from all profiles first, so the newest copy of a login wins.
final class ImportEngine: @unchecked Sendable {
    struct Options {
        var sources: [BrowserImport.Source]
        var types: Set<ImportDataType>
        /// Firefox primary passwords by source id.
        var primaryPasswords: [String: String] = [:]
        /// Where cookies go (the profile's store; a non-persistent one in tests).
        var dataStore: WKWebsiteDataStore
        /// false: settings are only described (`Report.settingsPlan`), not written (tests).
        var applySettings = true
        /// Window that receives Arc spaces and favorites.
        weak var model: BrowserModel?
        /// The system default browser: its settings win.
        var defaultBrowserBundleID: String?
        /// Vertical layout: the most visited imported bookmarks become favorites when there are
        /// none (false in setup, whose favorites page lets the user pick them).
        var fillsFavorites = true
        var historyFile = AppPaths.support.appendingPathComponent("History.sqlite")
    }

    struct SourceResult {
        var source: BrowserImport.Source
        var imported: [(ImportDataType, Int)] = []
        var skipped: [(ImportDataType, String)] = []
    }

    struct Report {
        var results: [SourceResult] = []
        var needsFullDiskAccess = false
        var safariPasswordsNeedExport = false
        /// Passwords the Keychain refused (not saved in Kite: keep the other browser's copy).
        var passwordsFailed = 0
        var passwordsAdded = 0, passwordsAlreadySaved = 0, passwordConflicts = 0, passwordsOlderCopies = 0
        var neverSaved = 0
        var cookiesAdded = 0, cookiesAlreadyInKite = 0, cookiesFromAnotherBrowser = 0
        var settingsSource: String?
        var settingsApplied: [String] = []
        var settingsNotApplied: [String] = []
        var settingsPlan: BrowserImport.ImportedSettings?
        var notes: [String] = []
        var cancelled = false

        func result(_ id: String) -> SourceResult? { results.first { $0.source.id == id } }
    }

    private let options: Options
    private let queue = DispatchQueue(label: "kite.import", qos: .userInitiated)
    private let lock = NSLock()
    private var cancelledFlag = false
    private var report = Report()

    /// Main thread: fraction done (0…1) and what is being read.
    var onProgress: (@MainActor (Double, String) -> Void)?
    /// Reading finishes before the final save of collected passwords and settings.
    var onRead: (@MainActor (String, ImportDataType, String) -> Void)?

    init(_ options: Options) { self.options = options }

    var isCancelled: Bool { lock.withLock { cancelledFlag } }
    func cancel() { lock.withLock { cancelledFlag = true } }

    static func applicable(_ type: ImportDataType, to source: BrowserImport.Source) -> Bool {
        switch type {
        case .bookmarks: source.hasBookmarks
        case .history: source.hasHistory
        case .passwords: source.hasPasswords
        case .cookies: source.hasCookies
        case .settings: source.hasSettings
        case .readingList: source.hasReadingList
        case .spaces: source.hasSpaces
        case .siteData: source.hasCookies && BrowserImport.hasLocalStorage(source)
        }
    }

    @MainActor
    func start(_ completion: @escaping @MainActor (Report) -> Void) {
        queue.async {
            self.run()
            let report = UncheckedBox(self.report)
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(report.value) } }
        }
    }

    // MARK: Run (background queue)

    private var chromiumKeys: [String: Result<Data, Error>] = [:]
    private var collectedLogins: [BrowserImport.ImportedLogin] = []
    private var collectedNever: [String] = []
    /// Bookmarks read this run (Vertical layout: the most visited become favorites).
    private var importedBookmarks: [(source: BrowserImport.Source, bookmarks: BrowserImport.Bookmarks)] = []
    private var settings: [(source: BrowserImport.Source, settings: BrowserImport.ImportedSettings)] = []
    /// Cookies Kite had before this run (domain, path, name → value) and those this run added.
    private var cookieKeys: [String: String] = [:]
    private var importedKeys = Set<String>()
    private var cookieSites: [String: String] = [:]   // registrable domain → source id that brought it
    /// Sites whose cookies from a source were already in Kite (an earlier import): their site data may follow.
    private var presentSites: [String: Set<String>] = [:]
    /// Sites where Kite holds a cookie of the same name with another value than a source's:
    /// a different session (maybe another account), so that source's site data stays out.
    private var differingSites: [String: Set<String>] = [:]

    private static let order: [ImportDataType] = [.bookmarks, .readingList, .spaces, .history, .passwords, .cookies, .siteData, .settings]

    /// Signed-in accounts bring their sites' localStorage along.
    static func wanted(_ type: ImportDataType, in types: Set<ImportDataType>) -> Bool {
        types.contains(type) || (type == .siteData && types.contains(.cookies))
    }

    private func run() {
        let types = options.types
        let steps = options.sources.flatMap { source in
            Self.order.filter { Self.wanted($0, in: types) && Self.applicable($0, to: source) }.map { (source, $0) }
        }
        if types.contains(.cookies) {
            let store = UncheckedBox(options.dataStore)
            cookieKeys = onMain { done in
                store.value.httpCookieStore.getAllCookies { cookies in
                    done(Dictionary(cookies.map { (Self.key($0), $0.value) }, uniquingKeysWith: { first, _ in first }))
                }
            }
        }
        var results: [String: SourceResult] = [:]
        for (index, (source, type)) in steps.enumerated() {
            if isCancelled { report.cancelled = true; break }
            progress(Double(index) / Double(max(steps.count, 1)), "Processing \(type.title.lowercased()) for \(source.displayName)…")
            notifyRead(source, type, "Reading")
            var result = results[source.id] ?? SourceResult(source: source)
            do {
                if let count = try step(type, source) { result.imported.append((type, count)) }
            } catch {
                // Safari's folder, and on macOS 27 Chrome's, Edge's, Brave's, Firefox's…: Full Disk Access only.
                if case BrowserImport.Failure.noAccess = error { report.needsFullDiskAccess = true }
                let reason: String
                if case BrowserImport.Failure.noAccess = error, source.engine == .safari {
                    reason = "needs Full Disk Access"
                } else {
                    reason = BrowserImport.message(for: error, source: source)
                }
                result.skipped.append((type, reason))
            }
            notifyRead(source, type, result.skipped.contains { $0.0 == type } ? "Skipped" : "Read")
            results[source.id] = result
        }
        report.results = options.sources.compactMap { results[$0.id] }
        if !isCancelled {
            progress(0.97, "Saving your import in Kite…")
            finishPasswords()
            finishSettings()
            if options.fillsFavorites { fillFavorites() }
        }
        if types.contains(.readingList), options.sources.contains(where: { !$0.hasReadingList }) {
            report.notes.append("Reading lists: only Safari’s and Orion’s can be imported. Chromium browsers keep theirs in sync storage Kite can’t read, and Firefox has none.")
        }
        report.notes.append("Addresses and payment cards aren’t imported. Add them in Settings ▸ Passwords & autofill, or let Kite save them the next time you type them.")
        progress(1, "Done")
    }

    private func notifyRead(_ source: BrowserImport.Source, _ type: ImportDataType, _ status: String) {
        guard let onRead else { return }
        DispatchQueue.main.async { onRead(source.id, type, status) }
    }

    private func progress(_ fraction: Double, _ text: String) {
        guard let onProgress else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { onProgress(fraction, text) } }
    }

    /// Runs `body` on the main thread and waits for it to call `done` (once).
    private func onMain<T>(_ body: @escaping @MainActor (@escaping (T) -> Void) -> Void) -> T {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResultBox<T>()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                body { value in box.value = value; semaphore.signal() }
            }
        }
        semaphore.wait()
        return box.value!
    }

    private final class ResultBox<T>: @unchecked Sendable { var value: T? }

    /// Imports one data type of one profile; nil = nothing to report.
    private func step(_ type: ImportDataType, _ source: BrowserImport.Source) throws -> Int? {
        if source.engine == .safari, source.needsAccess, type != .passwords { throw BrowserImport.Failure.noAccess }
        switch type {
        case .bookmarks:
            let read = try BrowserImport.readBookmarks(source)
            importedBookmarks.append((source, read))
            BrowserImport.importFavicons(source, for: read)
            let box = UncheckedBox(read)
            let title = "Imported from \(source.displayName)"
            return onMain { done in done(BrowserImport.merge(box.value, into: title)) }

        case .readingList:
            let items = try BrowserImport.readBookmarks(source).readingList
            let box = UncheckedBox(items)
            return onMain { done in
                var added = 0
                for (url, title) in box.value where !ReadingList.shared.contains(url) {
                    ReadingList.shared.add(url: url, title: title)
                    added += 1
                }
                done(added)
            }

        case .spaces:
            let sidebar = UncheckedBox(source.key == "dia" ? try BrowserImport.readDiaSpaces(source, key: key(for: source))
                                                           : try BrowserImport.readArcSpaces())
            let model = UncheckedBox(options.model)
            let added: Int? = onMain { done in
                guard let model = model.value ?? Self.frontModel() else { done(nil); return }
                done(Self.importArcSpaces(sidebar.value, into: model))
            }
            guard let added else { throw BrowserImport.Failure.message("Open a Kite window first.") }
            return added

        case .history:
            let writer = HistoryWriter(file: options.historyFile)
            var total = 0
            try BrowserImport.streamHistory(source) { batch in
                guard !isCancelled else { return }
                total += writer.write(batch)
            }
            // The navigation journal (Net D) starts from the source's per-visit timeline (hashed).
            if !isCancelled, let visits = try? NavJournal.importVisits(from: source), !visits.isEmpty {
                DispatchQueue.main.async { MainActor.assumeIsolated { NavJournal.shared.seed(visits) } }
            }
            return total

        case .passwords:
            let read: BrowserImport.PasswordRead
            switch source.engine {
            case .chromium:
                read = try BrowserImport.readChromiumPasswords(source, key: key(for: source))
            case .firefox:
                read = try BrowserImport.readFirefoxPasswords(source, primaryPassword: options.primaryPasswords[source.id])
            case .safari:
                report.safariPasswordsNeedExport = true
                throw BrowserImport.Failure.message("Safari doesn’t let other apps read its passwords. In Safari choose File ▸ Export ▸ Passwords…, then use “Import Safari Passwords…” here.")
            case .orion, .duckduckgo:
                throw BrowserImport.Failure.message("\(source.browser) keeps its passwords where other apps can’t read them. Export them from \(source.browser) as a CSV file and import that file.")
            }
            collectedLogins += read.logins
            collectedNever += read.never
            if read.undecryptable > 0, read.logins.isEmpty {
                throw BrowserImport.Failure.message("\(source.browser)’s passwords couldn’t be decrypted.")
            }
            return read.logins.count   // corrected after the merge (duplicates, conflicts)

        case .cookies:
            var added = 0, decryptFailures = 0, total = 0
            let handle: (BrowserImport.CookieRead) -> Void = { read in
                decryptFailures += read.undecryptable
                total += read.cookies.count + read.undecryptable
                added += self.addCookies(read.cookies, from: source)
            }
            switch source.engine {
            case .chromium: try BrowserImport.readChromiumCookies(source, key: key(for: source), handle)
            case .firefox: try BrowserImport.readFirefoxCookies(source, handle)
            case .safari: handle(try BrowserImport.readSafariCookies(source))
            case .orion:
                guard let id = source.bundleIDs.first else { throw BrowserImport.Failure.unreadable }
                handle(try BrowserImport.readBinaryCookies(BrowserImport.orionCookiesFile(id)))
            case .duckduckgo: throw BrowserImport.Failure.unreadable
            }
            if decryptFailures > 0, decryptFailures == total {
                throw BrowserImport.Failure.message("\(source.browser)’s cookies couldn’t be decrypted.")
            }
            return added

        case .siteData:
            // Only sites this browser's sign-in is Kite's now (imported this run, or already there).
            var sites = Set(cookieSites.filter { $0.value == source.id }.keys)
            sites.formUnion((presentSites[source.id] ?? []).filter { cookieSites[$0] == nil })
            sites.subtract(differingSites[source.id] ?? [])
            let origins = try BrowserImport.readLocalStorage(source, sites: sites)
            guard !origins.isEmpty else { return nil }
            let box = UncheckedBox((origins, options.dataStore))
            return onMain { done in LocalStorageWriter.write(box.value.0, into: box.value.1) { done($0) } }

        case .settings:
            let read = try BrowserImport.readSettings(source)
            guard !read.isEmpty else { return nil }
            settings.append((source, read))
            return nil
        }
    }

    private func key(for source: BrowserImport.Source) throws -> Data {
        let service = source.safeStorage ?? source.key
        if let cached = chromiumKeys[service] { return try cached.get() }
        let result = Result { try BrowserImport.chromiumKey(for: source) }
        chromiumKeys[service] = result
        return try result.get()
    }

    // MARK: Cookies

    private static func key(_ cookie: HTTPCookie) -> String { "\(cookie.domain.lowercased())\t\(cookie.path)\t\(cookie.name)" }

    /// Adds cookies Kite doesn't have. A site's cookies come from one browser only:
    /// mixing two browsers' sessions of the same site would break both sign-ins.
    private func addCookies(_ cookies: [HTTPCookie], from source: BrowserImport.Source) -> Int {
        var fresh: [HTTPCookie] = []
        for cookie in cookies {
            if isCancelled { break }
            let key = Self.key(cookie)
            var host = cookie.domain.lowercased()
            if host.hasPrefix(".") { host.removeFirst() }
            let site = SiteOrigin.registrable(host)
            if let present = cookieKeys[key] {
                report.cookiesAlreadyInKite += 1
                if present == cookie.value { presentSites[source.id, default: []].insert(site) }
                else { differingSites[source.id, default: []].insert(site) }
                continue
            }
            if let owner = cookieSites[site], owner != source.id { report.cookiesFromAnotherBrowser += 1; continue }
            guard importedKeys.insert(key).inserted else { continue }
            cookieSites[site] = source.id
            fresh.append(cookie)
        }
        guard !fresh.isEmpty else { return 0 }
        report.cookiesAdded += fresh.count
        let box = UncheckedBox((fresh, options.dataStore))
        return onMain { done in
            let (cookies, store) = box.value
            var pending = cookies.count
            for cookie in cookies {
                store.httpCookieStore.setCookie(cookie) {
                    pending -= 1
                    if pending == 0 { done(cookies.count) }
                }
            }
        }
    }

    // MARK: Passwords

    private func finishPasswords() {
        guard options.types.contains(.passwords), !collectedLogins.isEmpty || !collectedNever.isEmpty else { return }
        // Newest copy of each login across all browsers.
        var best: [Login: BrowserImport.ImportedLogin] = [:]
        var older = 0
        for item in collectedLogins {
            if let current = best[item.login] {
                if current.password != item.password { older += 1 }
                if item.modified > current.modified { best[item.login] = item }
            } else {
                best[item.login] = item
            }
        }
        let winners = UncheckedBox(Array(best.values))
        let never = UncheckedBox(Array(Set(collectedNever)))
        let outcome: (added: Int, failed: Int, same: Int, conflicts: Int, never: Int, perSource: [String: Int]) = onMain { done in
            let store = PasswordStore.shared
            store.whenLoaded {
                let saved = Set(store.logins)
                let existing = winners.value.map(\.login).filter { saved.contains($0) }
                store.passwords(for: existing) { secrets in
                    var add: [(Login, String)] = []
                    var same = 0, conflicts = 0
                    var sources: [Login: String] = [:]
                    for item in winners.value {
                        if saved.contains(item.login) {
                            if secrets[item.login] == item.password { same += 1 } else { conflicts += 1 }
                        } else {
                            add.append((item.login, item.password))
                            sources[item.login] = item.source
                        }
                    }
                    var neverAdded = 0
                    for origin in never.value {
                        guard let site = SiteOrigin(string: origin), !store.isNeverSaved(site),
                              !store.logins.contains(where: { $0.origin == site }) else { continue }
                        store.setNeverSave(site.string, true)
                        neverAdded += 1
                    }
                    guard !add.isEmpty else { done((0, 0, same, conflicts, neverAdded, [:])); return }
                    store.save(add) { _ in
                        // Only what the Keychain really holds now counts as added.
                        let persisted = Set(store.logins)
                        var perSource: [String: Int] = [:]
                        for (login, _) in add where persisted.contains(login) { perSource[sources[login] ?? "", default: 0] += 1 }
                        let added = perSource.values.reduce(0, +)
                        done((added, add.count - added, same, conflicts, neverAdded, perSource))
                    }
                }
            }
        }
        report.passwordsAdded = outcome.added
        report.passwordsFailed = outcome.failed
        if outcome.failed > 0 {
            report.notes.append("\(outcome.failed) password\(outcome.failed == 1 ? "" : "s") couldn’t be saved to the Keychain and \(outcome.failed == 1 ? "is" : "are") not in Kite. Keep the copy in your other browser and import again.")
        }
        report.passwordsAlreadySaved = outcome.same
        report.passwordConflicts = outcome.conflicts
        report.passwordsOlderCopies = older
        report.neverSaved = outcome.never
        // Per profile: the passwords it actually added.
        for index in report.results.indices {
            let name = report.results[index].source.displayName
            report.results[index].imported = report.results[index].imported.map { entry in
                entry.0 == .passwords ? (.passwords, outcome.perSource[name] ?? 0) : entry
            }
        }
    }

    // MARK: Settings

    private func finishSettings() {
        guard options.types.contains(.settings), !settings.isEmpty else { return }
        let chosen = settings.first { entry in options.defaultBrowserBundleID.map { entry.source.bundleIDs.contains($0) } ?? false }
            ?? settings[0]
        report.settingsSource = chosen.source.displayName
        report.settingsPlan = chosen.settings
        let plan = UncheckedBox(chosen.settings)
        let apply = options.applySettings
        let described: ([String], [String]) = onMain { done in done(Self.applySettings(plan.value, write: apply)) }
        report.settingsApplied = described.0
        report.settingsNotApplied = described.1
        if let index = report.results.firstIndex(where: { $0.source.id == chosen.source.id }) {
            report.results[index].imported.append((.settings, described.0.count))
        }
    }

    /// Maps imported settings onto Kite's preferences. Returns what was (or, with
    /// `write: false`, would be) changed, and what has no Kite equivalent.
    @MainActor
    static func applySettings(_ s: BrowserImport.ImportedSettings, write: Bool) -> (applied: [String], notApplied: [String]) {
        let prefs = Preferences.shared
        var applied: [String] = [], skipped: [String] = []
        if let engine = s.searchEngine {
            if write { prefs.searchEngine = engine }
            applied.append("Search engine: \(engine.title)")
        } else if let name = s.unknownSearchEngine {
            skipped.append("Search engine “\(name)” (not offered by Kite)")
        }
        if let restore = s.restoreSession {
            if write { prefs.restoreSession = restore }
            applied.append("Reopen tabs at launch: \(restore ? "on" : "off")")
        }
        if let bar = s.showBookmarksBar {
            if write { prefs.showBookmarksBar = bar }
            applied.append("Bookmarks bar: \(bar ? "always shown" : "hidden")")
        }
        if let suggestions = s.searchSuggestions {
            if write { prefs.searchSuggestions = suggestions }
            applied.append("Search suggestions: \(suggestions ? "on" : "off")")
        }
        if !s.siteZoom.isEmpty {
            if write { for (host, zoom) in s.siteZoom { SiteSettings.shared.setZoom(CGFloat(zoom), for: host) } }
            applied.append(s.siteZoom.count == 1 ? "Zoom level of 1 site" : "Zoom levels of \(s.siteZoom.count) sites")
        }
        if s.homePage != nil { skipped.append("Home page (Kite opens the New Tab page)") }
        if !s.startupPages.isEmpty { skipped.append("Startup pages (Kite reopens your last tabs or a New Tab page)") }
        if let zoom = s.defaultZoom { skipped.append("Default zoom \(Int((zoom * 100).rounded())) % (Kite has no default zoom setting)") }
        if s.downloadFolder != nil { skipped.append("Download folder (Kite saves to your Downloads folder)") }
        return (applied, skipped)
    }

    // MARK: Favorites (Vertical layout)

    /// Favorites a Vertical window starts with: a 4 × 2 grid of site icons.
    static let favoritesFromBookmarks = 8

    /// The Vertical layout has no bookmarks bar: when its favorites are still empty, the
    /// imported bookmarks of the most visited sites (one per site, by the source browser's
    /// own visit counts; bookmark order without history) become its favorites.
    private func fillFavorites() {
        guard options.types.contains(.bookmarks), !importedBookmarks.isEmpty else { return }
        var picks: [(title: String, url: URL)] = []
        for (source, bookmarks) in importedBookmarks {
            let links = bookmarks.links.filter { ["http", "https"].contains($0.url.scheme?.lowercased() ?? "") }
            guard !links.isEmpty else { continue }
            let visits = BrowserImport.siteVisits(source)
            func site(_ url: URL) -> String { SiteOrigin.registrable(url.host?.lowercased() ?? "") }
            // Stable: equal counts keep the bookmarks' order (bar first).
            let ranked = links.enumerated().sorted { a, b in
                let (x, y) = (visits[site(a.element.url)] ?? 0, visits[site(b.element.url)] ?? 0)
                return x != y ? x > y : a.offset < b.offset
            }.map(\.element)
            picks += ranked
        }
        var sites = Set<String>()
        picks = picks.filter { sites.insert(SiteOrigin.registrable($0.url.host?.lowercased() ?? "")).inserted }
        let box = UncheckedBox((Array(picks.prefix(Self.favoritesFromBookmarks)), options.model))
        let added: Int = onMain { done in
            guard Preferences.shared.interface == .arc, let model = box.value.1 ?? Self.frontModel() else { done(0); return }
            done(Self.addFavorites(box.value.0, to: model))
        }
        if added > 0 {
            report.notes.append(added == 1 ? "Your most visited bookmark is now a favorite at the top of the sidebar."
                                           : "Your \(added) most visited bookmarks are now favorites at the top of the sidebar.")
        }
    }

    /// Adds `links` as favorites when the window has none yet. Returns how many were added.
    @MainActor
    static func addFavorites(_ links: [(title: String, url: URL)], to model: BrowserModel) -> Int {
        guard model.favorites.isEmpty, !model.isPrivate else { return 0 }
        for link in links {
            let tab = Tab(url: link.url, title: link.title, kind: .favorite, isPrivate: false)
            tab.owner = model
            model.move(tab, to: .favorites, index: .max)
            if FaviconStore.shared.cachedIcon(for: link.url) == nil {
                FaviconStore.shared.prefetch(link.url) { [weak tab] image in tab?.favicon = image }
            }
        }
        model.structureDidChange()
        return links.count
    }

    // MARK: Arc spaces

    @MainActor
    static func frontModel() -> BrowserModel? {
        guard let app = NSApp.delegate as? AppDelegate else { return nil }
        if let front = app.frontController, !front.model.isPrivate { return front.model }
        return app.windows.first { !$0.model.isPrivate }?.model
    }

    /// Arc favorites → Kite favorites, Arc spaces → Kite spaces (matched by name)
    /// with their pinned tabs and top-level folders. Tabs load only when opened.
    /// Returns the number of tabs added (existing URLs are skipped).
    @MainActor
    static func importArcSpaces(_ sidebar: BrowserImport.ArcSidebar, into model: BrowserModel) -> Int {
        var added = 0
        func address(_ tab: Tab) -> String? { (tab.homeURL ?? tab.url)?.absoluteString }
        var favorites = Set(model.favorites.compactMap(address))
        for favorite in sidebar.favorites where favorites.insert(favorite.url.absoluteString).inserted {
            let tab = Tab(url: favorite.url, title: favorite.title, kind: .favorite, isPrivate: model.isPrivate)
            tab.owner = model
            model.move(tab, to: .favorites, index: .max)
            added += 1
        }
        let selected = model.currentSpaceIndex
        for arcSpace in sidebar.spaces where !arcSpace.pinned.isEmpty {
            let space: Space
            if let existing = model.spaces.first(where: { $0.name.localizedCaseInsensitiveCompare(arcSpace.title) == .orderedSame }) {
                space = existing
            } else {
                model.addSpace(name: arcSpace.title, icon: arcSpace.icon ?? "circle.fill")
                space = model.spaces[model.spaces.count - 1]
            }
            var present = Set(space.pinned.compactMap(address))
            func tab(_ title: String, _ url: URL, folder: UUID?) -> Tab? {
                guard present.insert(url.absoluteString).inserted else { return nil }
                let tab = Tab(url: url, title: title, kind: .pinned, isPrivate: model.isPrivate)
                tab.owner = model
                tab.folderID = folder
                return tab
            }
            func links(_ items: [BrowserImport.Item]) -> [(String, URL)] {
                items.flatMap { item -> [(String, URL)] in
                    switch item {
                    case .link(let title, let url): return [(title, url)]
                    case .folder(let folder): return links(folder.children)
                    }
                }
            }
            for item in arcSpace.pinned {
                switch item {
                case .link(let title, let url):
                    if let new = tab(title, url, folder: nil) { space.pinned.append(new); added += 1 }
                case .folder(let arcFolder):
                    let folder = space.folders.first { $0.name == arcFolder.title }
                        ?? PinnedFolder(name: arcFolder.title, position: space.pinned.filter { space.isTopLevel($0) }.count)
                    let tabs = links(arcFolder.children).compactMap { tab($0.0, $0.1, folder: folder.id) }
                    guard !tabs.isEmpty else { continue }
                    if !space.folders.contains(where: { $0 === folder }) { space.folders.append(folder) }
                    space.pinned += tabs
                    added += tabs.count
                }
            }
            model.updateSpace(space)
        }
        if model.currentSpaceIndex != selected { model.selectSpace(at: selected) }
        model.structureDidChange()
        return added
    }
}
