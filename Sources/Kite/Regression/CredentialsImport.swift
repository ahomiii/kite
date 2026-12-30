#if DEBUG
import AppKit
@preconcurrency import LocalAuthentication
import LoginSyncKit
import SQLite3
import WebKit

/// Regression tests: what comes over from other browsers. Every browser folder is made by the case itself, in a
/// folder of its own; no real browser's profile and no keychain is read.
@MainActor
enum CredentialsImport {
    /// A database with these statements run on it.
    static func database(_ url: URL, _ statements: [String]) -> Bool {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { return false }
        return statements.allSatisfy { sqlite3_exec(db, $0, nil, nil, nil) == SQLITE_OK }
    }

    static func write(_ text: String, _ url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: url)
    }

    /// The home folder the import looks in, until the case ends.
    static func home(_ t: RegressionTest) -> URL {
        let home = t.folder()
        let old = (BrowserImport.testRoot, BrowserImport.testSafeStorage)
        BrowserImport.testRoot = home
        BrowserImport.testSafeStorage = ["Chrome Safe Storage": "fixture"]
        t.afterwards { (BrowserImport.testRoot, BrowserImport.testSafeStorage) = old }
        return home
    }

    static func chrome(_ home: URL) -> URL { home.appendingPathComponent("Library/Application Support/Google/Chrome/Default") }

    /// Chrome's saved logins (not encrypted: a value without a version prefix is plain): site, username, password, unix time.
    static func logins(_ file: URL, _ rows: [(String, String, String, Int64)]) -> Bool {
        database(file, ["""
            CREATE TABLE logins(origin_url TEXT, signon_realm TEXT, username_value TEXT, password_value BLOB,
                                blacklisted_by_user INTEGER, date_password_modified INTEGER, date_created INTEGER)
            """] + rows.map {
            let time = ($0.3 + 11_644_473_600) * 1_000_000
            return "INSERT INTO logins VALUES('\($0.0)/', '\($0.0)/', '\($0.1)', CAST('\($0.2)' AS BLOB), 0, \(time), \(time))"
        })
    }

    /// Kept: WebKit's network process may quit with the last store, and the next store's first call then never answers.
    static let scratch = WKWebsiteDataStore.nonPersistent()

    static func run(_ sources: [BrowserImport.Source], _ types: Set<ImportDataType>, _ store: WKWebsiteDataStore) async -> ImportEngine.Report {
        let engine = ImportEngine(.init(sources: sources, types: types, dataStore: store, applySettings: false, fillsFavorites: false))
        return await withCheckedContinuation { done in engine.start { nonisolated(unsafe) let report = $0; done.resume(returning: report) } }
    }

    /// Accepts every login but those of `refused`.
    final class Refusing: CredentialBackend, @unchecked Sendable {
        let memory = MemoryBackend()
        let refused: Set<String>
        init(_ refused: Set<String>) { self.refused = refused }
        func list() -> [Login] { memory.list() }
        func read(_ login: Login, context: LAContext?) -> String? { memory.read(login, context: context) }
        func addIfMissing(_ login: Login, password: String, context: LAContext?) -> Bool {
            !refused.contains(login.username) && memory.addIfMissing(login, password: password, context: context)
        }
        func write(_ login: Login, password: String, context: LAContext?) -> Bool {
            !refused.contains(login.username) && memory.write(login, password: password, context: context)
        }
        func delete(_ login: Login, context: LAContext?) -> Bool { memory.delete(login, context: context) }
    }

    static let varintMax63: [UInt8] = [UInt8](repeating: 0xFF, count: 8) + [0x7F]      // 2^63 - 1
    static let varintMax64: [UInt8] = [UInt8](repeating: 0xFF, count: 9) + [0x01]      // 2^64 - 1

    static let cases: [RegressionCase] = [
        // MARK: Browsers and bookmarks

        RegressionCase("a545abcc opera-profile-once", "Opera 103 and later profiles were listed twice in the import") { t in
            let base = home(t).appendingPathComponent("Library/Application Support/com.operasoftware.Opera")
            for folder in [base, base.appendingPathComponent("Default")] {
                write("{}", folder.appendingPathComponent("Preferences"))
                write(#"{"roots":{}}"#, folder.appendingPathComponent("Bookmarks"))
            }
            let sources = BrowserImport.sources(only: "opera")
            t.equal(sources.map(\.id), ["opera/Default"], "one profile")
            t.equal(sources.first?.directory.lastPathComponent, "Default", "the one Opera uses")
        },
        RegressionCase("f5e3fc4c endless-bookmark-folders", "A bookmark file whose folders contain each other, or nest endlessly, crashed the import") { t in
            let home = home(t), base = home.appendingPathComponent("Library/Application Support/Firefox")
            write("[Profile0]\nName=default\nIsRelative=1\nPath=Profiles/fixture.default\n", base.appendingPathComponent("profiles.ini"))
            t.check(database(base.appendingPathComponent("Profiles/fixture.default/places.sqlite"), [
                "CREATE TABLE moz_places(id INTEGER, url TEXT)",
                "CREATE TABLE moz_bookmarks(id INTEGER, type INTEGER, parent INTEGER, title TEXT, fk INTEGER, position INTEGER, guid TEXT)",
                "INSERT INTO moz_bookmarks VALUES(1, 2, 0, 'bar', NULL, 0, 'toolbar_____'), (2, 2, 3, 'a', NULL, 0, 'a'), (3, 2, 2, 'b', NULL, 0, 'b'), (2, 2, 1, 'a', NULL, 1, 'c')",
            ]), "a Firefox profile")
            func depth(_ items: [BrowserImport.Item]) -> Int {
                var level = items, count = 0
                while case .folder(let folder)? = level.first { count += 1; level = folder.children }
                return count
            }
            guard let firefox = BrowserImport.sources(only: "firefox").first, let read = try? BrowserImport.readBookmarks(firefox) else { t.check(false, "the bookmarks are read"); return }
            let cycle = depth(read.bar)
            t.check((1...64).contains(cycle), "folders inside each other end", "\(cycle) deep")
            var json = ""
            for _ in 0..<200 { json += #"{"type":"folder","name":"f","children":["# }
            json += String(repeating: "]}", count: 200)
            write(#"{"roots":{"bookmark_bar":{"children":["# + json + "]}}}", chrome(home).appendingPathComponent("Bookmarks"))
            guard let source = BrowserImport.sources(only: "chrome").first, let deep = try? BrowserImport.readBookmarks(source) else { t.check(false, "Chrome's are read"); return }
            t.check((1...64).contains(depth(deep.bar)), "very deep folders are cut", "\(depth(deep.bar)) deep")
        },
        RegressionCase("c2446b9a html-bookmark-ampersand", "Imported HTML bookmarks with & in the address opened broken links") { t in
            let store = BookmarkStore.shared
            let before = store.root.other.children?.count ?? 0
            let count = store.importHTML(#"<DL><p><DT><A HREF="https://amp.example/?x=1&amp;y=2">Tom &amp; Jerry</A></DL>"#)
            t.equal(count, 1, "one bookmark")
            guard let folder = store.root.other.children?.last, (store.root.other.children?.count ?? 0) == before + 1 else { t.check(false, "a folder for them"); return }
            t.equal(folder.children?.first?.url?.absoluteString, "https://amp.example/?x=1&y=2", "its address")
            t.equal(folder.children?.first?.title, "Tom & Jerry", "its title")
            store.remove(folder)
        },

        // MARK: Damaged files

        RegressionCase("b5d84686 damaged-storage-file", "A damaged browser storage file crashed the import") { t in
            var applied = 0
            for huge in [varintMax63, varintMax64] {
                let head: [UInt8] = [1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0]
                LevelDB.batch(head + [1] + huge + [0x61, 0x62]) { _, _, _ in applied += 1 }                 // the key's length
                LevelDB.batch(head + [1, 1, 0x61] + huge + [0x62]) { _, _, _ in applied += 1 }              // the value's
                LevelDB.batch(head + [0] + huge + [0x61]) { _, _, _ in applied += 1 }                       // a deletion's key
                let restarts: [UInt8] = [0, 0, 0, 0, 1, 0, 0, 0]
                t.check(LevelDB.entries([0] + huge + [1, 0x61, 0x62] + restarts).isEmpty, "a block entry's key length")
                t.check(LevelDB.entries([0, 1] + huge + [0x61, 0x62] + restarts).isEmpty, "a block entry's value length")
                t.check(LevelDB.entries(huge + [1, 1, 0x61, 0x62] + restarts).isEmpty, "a block entry's shared length")
                t.check(Snappy.decompress(huge + [0, 0x61]) == nil, "Snappy's size")
                // A table whose index is said to be there.
                for handle in [huge + [16], [16] + huge] {
                    var footer: [UInt8] = [0, 0] + handle
                    footer += [UInt8](repeating: 0, count: 40 - footer.count) + [0x57, 0xFB, 0x80, 0x8B, 0x24, 0x75, 0x47, 0xDB]
                    LevelDB.readTable([UInt8](repeating: 0, count: 64) + footer) { _, _, _ in applied += 1 }
                }
            }
            t.equal(applied, 0, "nothing is read from them")
        },
        RegressionCase("b5d84686 damaged-zoom", "A damaged zoom value imported from Chrome gave an infinite page zoom") { t in
            let folder = chrome(home(t))
            write(#"{"roots":{}}"#, folder.appendingPathComponent("Bookmarks"))
            write(#"""
                {"partition":{"default_zoom_level":{"x":1e9},
                 "per_host_zoom_levels":{"x":{"a.example":1e9,"b.example":{"zoom_level":-1e9},"c.example":1}}}}
                """#, folder.appendingPathComponent("Preferences"))
            guard let source = BrowserImport.sources(only: "chrome").first, let settings = try? BrowserImport.readSettings(source) else { t.check(false, "the settings are read"); return }
            t.check(settings.defaultZoom == nil, "no zoom from a damaged value", "\(String(describing: settings.defaultZoom))")
            t.equal(settings.siteZoom, ["c.example": 1.2], "only the sound site's zoom")
        },
        RegressionCase("c2446b9a damaged-history-time", "A damaged history time from another browser crashed the import") { t in
            let folder = chrome(home(t))
            let now = Int64(Date().timeIntervalSince1970 + 11_644_473_600) * 1_000_000
            let start = 0x2000_0000 | 1   // a typed or followed page, not a redirect's middle
            t.check(database(folder.appendingPathComponent("History"), [
                "CREATE TABLE urls(id INTEGER, url TEXT, title TEXT, visit_count INTEGER, last_visit_time INTEGER, hidden INTEGER)",
                "CREATE TABLE visits(url INTEGER, visit_time INTEGER, transition INTEGER)",
                "INSERT INTO urls VALUES(1, 'https://ok.example/', '', 1, \(now), 0), (2, 'https://late.example/', '', 1, 0, 0), (3, 'https://early.example/', '', 1, 0, 0)",
                "INSERT INTO visits VALUES(1, \(now - 60_000_000), \(start)), (2, 9223372036854775807, \(start)), (3, -9223372036854775807, \(start)), (2, 253402300799000000, \(start)), (3, 1, \(start))",
            ]), "a history file")
            guard let source = BrowserImport.sources(only: "chrome").first, let visits = try? NavJournal.importVisits(from: source) else { t.check(false, "the history is read"); return }
            t.equal(visits.map(\.urlText).filter { !$0.contains("ok.example") }.count, 0, "damaged times are left out")
            t.equal(visits.count, 1, "the sound visit is kept")
            NavJournal.shared.seed(visits)
        },

        // MARK: Passwords

        RegressionCase("c2446b9a refused-passwords-are-not-counted", "Passwords the Keychain refused were reported as imported") { t in
            let folder = chrome(home(t))
            guard t.check(logins(folder.appendingPathComponent("Login Data"), [("https://one.example", "kept", "fixture-1", 1_700_000_000),
                                                                             ("https://two.example", "refused", "fixture-2", 1_700_000_000)]), "a Chrome profile"),
                  await CredentialsPasswords.use(Refusing(["refused"]), t), let source = BrowserImport.sources(only: "chrome").first else { return }
            let report = await run([source], [.passwords], scratch)
            t.equal(report.passwordsAdded, 1, "passwords imported")
            t.equal(report.passwordsFailed, 1, "passwords refused")
            t.equal(report.result("chrome/Default")?.imported.first { $0.0 == .passwords }?.1, 1, "the profile's count")
            t.check(report.notes.contains { $0.contains("couldn’t be saved") }, "the user is told", "\(report.notes)")
            let csv = "url,username,password\nhttps://three.example,kept,fixture-3\nhttps://four.example,refused,fixture-4\n"
            let result = await withCheckedContinuation { done in
                PasswordsPage.importCSV(csv) { value, _ in done.resume(returning: (value as? [String: Any] ?? [:]).compactMapValues { $0 as? Int }) }
            }
            t.equal([result["added"], result["failed"]], [1, 1], "a CSV file's (added, refused)")
        },
        RegressionCase("c2446b9a newest-password-of-one-browser", "With a login in both Chrome's profile and account store, the older password could win") { t in
            let folder = chrome(home(t))
            guard t.check(logins(folder.appendingPathComponent("Login Data"), [("https://one.example", "ada", "older-1", 1_600_000_000),
                                                                             ("https://two.example", "ada", "newer-2", 1_700_000_000)])
                          && logins(folder.appendingPathComponent("Login Data For Account"), [("https://one.example", "ada", "newer-1", 1_700_000_000),
                                                                                            ("https://two.example", "ada", "older-2", 1_600_000_000)]), "a Chrome profile"),
                  await CredentialsPasswords.use(MemoryBackend(), t), let source = BrowserImport.sources(only: "chrome").first else { return }
            _ = await run([source], [.passwords], scratch)
            var secrets: [String?] = []
            for site in ["https://one.example", "https://two.example"] { secrets.append(await t.password(Login(origin: SiteOrigin(string: site)!, username: "ada"))) }
            t.equal(secrets, ["newer-1", "newer-2"], "the newer password of each login")
        },

        // MARK: Site data

        RegressionCase("c2446b9a other-account-keeps-its-data", "Site data of one account was imported over another account signed in in Kite", timeout: 20) { t in
            let base = home(t).appendingPathComponent("Library/Application Support/Firefox"), profile = base.appendingPathComponent("Profiles/fixture.default")
            write("[Profile0]\nName=default\nIsRelative=1\nPath=Profiles/fixture.default\n", base.appendingPathComponent("profiles.ini"))
            let later = Int(Date().timeIntervalSince1970) + 86_400 * 30
            var ok = database(profile.appendingPathComponent("places.sqlite"), ["CREATE TABLE moz_places(id INTEGER)"])
                && database(profile.appendingPathComponent("cookies.sqlite"), [
                    "CREATE TABLE moz_cookies(host TEXT, name TEXT, value TEXT, path TEXT, expiry INTEGER, isSecure INTEGER, isHttpOnly INTEGER, sameSite INTEGER, originAttributes TEXT)",
                    "INSERT INTO moz_cookies VALUES('.mine.example', 'sid', 'theirs', '/', \(later), 1, 1, 0, ''), ('.mine.example', 'extra', 'x', '/', \(later), 1, 1, 0, ''), ('.free.example', 'sid', 'theirs', '/', \(later), 1, 1, 0, '')",
                ])
            for site in ["mine.example", "free.example"] {
                ok = ok && database(profile.appendingPathComponent("storage/default/https+++\(site)/ls/data.sqlite"), [
                    "CREATE TABLE data(key TEXT, conversion_type INTEGER, compression_type INTEGER, value BLOB)",
                    "INSERT INTO data VALUES('account', 1, 0, CAST('theirs' AS BLOB))",
                ])
            }
            guard t.check(ok, "a Firefox profile"), let source = BrowserImport.sources(only: "firefox").first else { return }
            let store = scratch, local = WebKitLocalStore(dataStore: store)
            let mine = HTTPCookie(properties: [.name: "sid", .value: "mine", .domain: ".mine.example", .path: "/", .secure: "TRUE", .expires: Date(timeIntervalSinceNow: 86_400)])!
            // A page of WebKit's in that store: without one (Chromium runs) macOS puts WebKit's network process to sleep
            // and the cookie calls answer much later.
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = store
            let page = WKWebView(frame: .zero, configuration: configuration)
            page.loadHTMLString("<title>awake</title>", baseURL: nil)
            t.afterwards { page.stopLoading() }
            _ = await t.until(4) { page.title == "awake" }
            await local.setCookies([mine])
            _ = await run([source], [.cookies], store)
            var free: [String: String]?
            _ = await t.poll(3) { free = await local.readStorage(origin: "https://free.example"); return free?.isEmpty == false }
            let kept = await local.readStorage(origin: "https://mine.example")
            t.equal(free, ["account": "theirs"], "a site without a session here gets its data")
            t.equal(kept, [:], "a site signed in differently here doesn't")
        },
        RegressionCase("63761a26 import-storage-after-a-timeout", "Imported site data was written into another site's storage, or a site was skipped, after one site timed out") { t in
            let store = WKWebsiteDataStore.nonPersistent()
            var loads = 0
            let foreign = WKWebView(frame: .zero).loadHTMLString("", baseURL: nil)
            CredentialsSync.onLoad(t) { view, _, previous in
                guard loads < 2, view.configuration.websiteDataStore === store else { return }
                loads += 1
                // The answers of a load that timed out before arrive during this one.
                if loads == 1 { view.navigationDelegate?.webView?(view, didFail: foreign, withError: URLError(.cancelled)) }
                else { view.navigationDelegate?.webView?(view, didFinish: previous) }
            }
            let origins = [BrowserImport.LocalStorageOrigin(origin: "https://first.example", items: ["first": "1"]),
                           BrowserImport.LocalStorageOrigin(origin: "https://second.example", items: ["second": "2"])]
            let written = await withCheckedContinuation { done in LocalStorageWriter.write(origins, into: store) { done.resume(returning: $0) } }
            t.equal(loads, 2, "both sites were opened")
            let local = WebKitLocalStore(dataStore: store)
            var first: [String: String]?, second: [String: String]?
            // What one page wrote reaches another process a moment later.
            _ = await t.poll(3) {
                first = await local.readStorage(origin: "https://first.example")
                second = await local.readStorage(origin: "https://second.example")
                return first?.isEmpty == false && second?.isEmpty == false
            }
            t.equal(first, ["first": "1"], "the first site's storage")
            t.equal(second, ["second": "2"], "the second site's storage")
            t.equal(written, 2, "sites written")
        },

        // MARK: Setup

        RegressionCase("c2446b9a import-rows-update", "The import's rows in setup never showed that a category was read", timeout: 25) { t in
            let folder = chrome(home(t))
            write(#"{"roots":{"bookmark_bar":{"children":[{"type":"url","name":"a","url":"https://row.example/"}]}}}"#, folder.appendingPathComponent("Bookmarks"))
            guard t.check(logins(folder.appendingPathComponent("Login Data"), []), "a Chrome profile") else { return }
            OnboardingSession.testFolderChoice = { _, folder in folder }
            OnboardingSession.testOptions = { $0.dataStore = scratch; $0.applySettings = false }
            t.afterwards {
                Onboarding.current?.closeNow()
                OnboardingSession.testFolderChoice = nil
                OnboardingSession.testOptions = nil
                if let folder = BookmarkStore.shared.all().first(where: { $0.url?.host == "row.example" }) { BookmarkStore.shared.remove(folder) }
            }
            Onboarding.showImport(browser: "chrome")
            @MainActor func state(_ key: String) async -> String {
                let page = await Onboarding.current?.pageState() ?? [:]
                return page[key].map { "\($0)" } ?? ""
            }
            @MainActor func eval(_ script: String) async -> String {
                guard let view = Onboarding.current?.webView else { return "" }
                return await withCheckedContinuation { done in view.evaluateJavaScript(script) { value, _ in done.resume(returning: value.map { "\($0)" } ?? "") } }
            }
            guard t.check(await t.poll(8) { await state("browser") == "chrome" }, "the import opens") else { return }
            // Every text a category's row ever has.
            _ = await eval("""
                window.rows = {};
                new MutationObserver(() => document.querySelectorAll('[id^="read-"]').forEach((e) => (window.rows[e.id] = window.rows[e.id] || new Set()).add(e.lastChild.textContent)))
                  .observe(document.querySelector('#importBody'), { subtree: true, childList: true, characterData: true }); 1
                """)
            for _ in 0..<4 {
                let now = await state("importState")
                if now == "running" || now == "done" { break }
                _ = await t.poll(3) { await eval("document.querySelector('#primary').disabled") == "0" }
                _ = await eval("document.querySelector('#primary').click(); 1")
                _ = await t.poll(4) { await state("importState") != now }
            }
            let end = await t.poll(8) { await state("importState") == "done" }, last = await state("importState")
            t.check(end, "the import ends", last)
            let rows = await eval("Object.entries(window.rows).map(([id, texts]) => id.split('-').pop() + '=' + ([...texts].some((x) => x === 'Read' || x === 'Skipped') ? 'read' : [...texts].join('|'))).sort().join()")
            t.equal(rows, "bookmarks=read,passwords=read", "each category's row")
        },
        RegressionCase("cf8a0c6d default-browser-asked-again-once", "Kite stopped being the default browser when its identifier changed, and was never asked again") { t in
            var asked = 0
            let old = (DefaultBrowser.testIsDefault, DefaultBrowser.testSetter)
            t.afterwards { (DefaultBrowser.testIsDefault, DefaultBrowser.testSetter) = old }
            DefaultBrowser.testIsDefault = false
            DefaultBrowser.testSetter = { done in asked += 1; done(true) }
            t.setDefault("identifierMigration.askDefaultBrowser", true)
            IdentifierMigration.askDefaultBrowserIfNeeded()
            t.equal(asked, 1, "macOS is asked to keep Kite the default")
            IdentifierMigration.askDefaultBrowserIfNeeded()
            t.equal(asked, 1, "only once")
        },
    ]
}
#endif
