#if DEBUG
import AppKit
import CommonCrypto
import CryptoKit
import SQLite3
import WebKit

/// Debug-only checks of the browser import against synthetic profiles
/// (Tests/Fixtures/Import, made by make_fixtures.py with known test keys):
///
///   Kite -KiteBackground YES -KiteDataDir <dir> -KitePasswordStore memory -restoreSession NO \
///        -agentAPIEnabled NO -KiteImportSelfTest YES [-KiteImportFixtures <Tests/Fixtures/Import>]
///
/// Imports every fixture profile into the temporary data dir (cookies into a
/// non-persistent store, settings described but not written), checks every item,
/// imports again (nothing may be added twice) and checks the fixture files were
/// never written. The Keychain is never read. Prints "IMPORT SELFTEST: n passed, m failed".
///
/// `-KiteImportDryRun YES` instead counts bookmarks, history and cookie rows of the
/// real browsers on this Mac (read-only, nothing decrypted, no Keychain) and prints
/// the numbers only.
@MainActor
enum ImportSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground else { return }
        if LaunchArguments.bool("KiteImportDryRun") { dryRun(); return }
        guard LaunchArguments.bool("KiteImportSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner()
            await runner.run()
            print(runner.log.joined(separator: "\n"))
            print("IMPORT SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    private static func dryRun() {
        DispatchQueue.global(qos: .userInitiated).async {
            var lines: [String] = []
            let sources = BrowserImport.sources()
            for source in sources {
                // No password rows, no Safari container (cookies): counts of bookmarks, history and cookie rows only.
                let counts = BrowserImport.counts(source, passwords: false, safariCookies: false)
                let cookies = source.engine == .safari ? "not counted" : "\(counts.cookies)"
                lines.append("  \(source.id) [\(source.browser)]: bookmarks \(counts.bookmarks), history \(counts.history), cookies \(cookies)"
                             + (source.engine == .safari ? ", reading list \(counts.readingList)" : "")
                             + (source.needsAccess ? " (needs Full Disk Access)" : ""))
            }
            lines.append("  keychain reads: \(BrowserImport.keychainReads)")
            print("IMPORT DRY RUN: \(sources.count) profiles\n" + lines.joined(separator: "\n"))
            fflush(stdout)
            exit(0)
        }
    }

    @MainActor private final class Runner {
        var log: [String] = []
        var passed = 0, failed = 0

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; log.append("  ok   \(name)") } else { failed += 1; log.append("  FAIL \(name)") }
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func background<T>(_ body: @escaping () -> T) async -> T {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let value = UncheckedBox(body())
                    continuation.resume(returning: value.value)
                }
            }
        }

        func fixtures() -> URL? {
            let candidates = [LaunchArguments.string("KiteImportFixtures").map { URL(fileURLWithPath: $0) },
                              Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
                                  .appendingPathComponent("Tests/Fixtures/Import"),
                              URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Tests/Fixtures/Import")]
            return candidates.compactMap { $0 }.first {
                FileManager.default.fileExists(atPath: $0.appendingPathComponent("home/Library").path)
            }
        }

        /// path → SHA-256 of every file under `root` (to prove nothing was written).
        func snapshot(_ root: URL) -> [String: Data] {
            var result: [String: Data] = [:]
            let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
            while let url = enumerator?.nextObject() as? URL {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                      let data = try? Data(contentsOf: url) else { continue }
                result[url.path.replacingOccurrences(of: root.path, with: "")] = Data(SHA256.hash(data: data))
            }
            return result
        }

        func run() async {
            guard let fixtures = fixtures() else { check(false, "fixtures found (pass -KiteImportFixtures <dir>)"); return }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("KiteImportSelfTest-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: temp) }
            let home = temp.appendingPathComponent("home")
            do {
                try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: fixtures.appendingPathComponent("home"), to: home)
            } catch { check(false, "copy fixtures: \(error)"); return }
            let before = snapshot(home)
            BrowserImport.testRoot = home
            BrowserImport.testSafeStorage = ["Chrome Safe Storage": "kite-test-chrome-safe-storage",
                                             "Brave Safe Storage": "kite-test-brave-safe-storage"]
            defer { BrowserImport.testRoot = nil; BrowserImport.testSafeStorage = nil }

            primitives()
            chromeBookmarkFiles(temp)
            chrome158(fixtures)
            favoritesAndIcons()
            await otherBrowsers(temp, fixtures: home)
            BrowserImport.testRoot = home
            let sources = await background { BrowserImport.sources() }
            discovery(sources)
            await counting(sources)
            settingsReaders(sources)
            localStorageReaders(sources)

            let store = WKWebsiteDataStore.nonPersistent()
            let model = BrowserModel(isPrivate: false)
            guard let dev = sources.first(where: { $0.id == "firefox/efgh5678.dev-edition-default" }) else { return }
            var options = ImportEngine.Options(sources: sources, types: Set(ImportDataType.allCases),
                                               primaryPasswords: [dev.id: "kite-primary"], dataStore: store)
            options.applySettings = false
            options.model = model
            let first = await importAll(options)
            await firstRun(first, store: store, model: model)
            await safariCSV(fixtures)
            let second = await importAll(options)
            secondRun(second, model: model)
            await settingsChoice(sources, store: store)
            await assistantWindow(summary: first)

            let after = snapshot(home)
            check(after == before, "fixture files unchanged and no files added next to them (\(after.count) files)")
            check(BrowserImport.keychainReads == 0, "the Keychain was never read")
        }

        // MARK: Pieces

        /// Every browser added beyond the fixture set: each table entry resolves its folder, name,
        /// keychain item and app; Orion, DuckDuckGo and Dia's sidebar read from files built here.
        func otherBrowsers(_ temp: URL, fixtures: URL) async {
            let fm = FileManager.default
            let home = temp.appendingPathComponent("other-home")
            let support = home.appendingPathComponent("Library/Application Support")
            func write(_ data: Data, _ path: String, in root: URL? = nil) {
                let url = (root ?? support).appendingPathComponent(path)
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url)
            }
            let bookmarks = (try? JSONSerialization.data(withJSONObject: ["roots": ["bookmark_bar": ["type": "folder", "children": [
                ["type": "url", "name": "Site", "url": "https://other.example/"]]]]])) ?? Data()
            let added = BrowserImport.chromiumBrowsers.filter {
                !["chrome", "chrome-beta", "chrome-dev", "chrome-canary", "brave", "brave-beta", "brave-nightly", "edge", "edge-beta",
                  "edge-dev", "edge-canary", "arc", "vivaldi", "opera", "opera-gx", "chromium"].contains($0.key)
            }
            for browser in added {
                let profile = browser.profilePrefix.map { "\($0)1234" } ?? "Default"
                for file in ["Bookmarks", "History", "Login Data", "Cookies", "Preferences"] {
                    write(file == "Bookmarks" ? bookmarks : Data(), "\(browser.path)/\(profile)/\(file)")
                }
                write(Data(), "\(browser.path)/Local State")
            }
            // Atlas also keeps an empty Default (no data: not listed).
            try? fm.createDirectory(at: support.appendingPathComponent("com.openai.atlas/browser-data/host/Default"), withIntermediateDirectories: true)
            let ini = "[Profile0]\nName=default-release\nIsRelative=1\nPath=Profiles/p1.default\nDefault=1\n"
            write(Data(ini.utf8), "MullvadBrowser/profiles.ini")
            write(Data(), "MullvadBrowser/Profiles/p1.default/places.sqlite")
            write(Data("[Profile0]\nName=default-esr\nIsRelative=1\nPath=Profiles/e1.default-esr\n".utf8), "Firefox/profiles.ini")
            write(Data(), "Firefox/Profiles/e1.default-esr/places.sqlite")
            write(Data(), "Bookmarks.plist", in: home.appendingPathComponent("Library/SafariTechnologyPreview"))
            write(Data(), "Data/Library/Application Support/Bookmarks.sqlite",
                  in: home.appendingPathComponent("Library/Containers/com.duckduckgo.macos.browser"))
            try? fm.createDirectory(at: support.appendingPathComponent("Orion RC/Defaults"), withIntermediateDirectories: true)
            write(Data(), "Orion RC/Defaults/history")
            orionFixture(support.appendingPathComponent("Orion"), fixtures: fixtures, home: home)
            let ddg = home.appendingPathComponent("Library/Containers/com.duckduckgo.macos.browser/Data/Library/Application Support/Bookmarks.sqlite")
            try? fm.removeItem(at: ddg)
            duckDuckGoFixture(ddg)
            let diaKey = ImportCrypto.chromiumKey(safeStoragePassword: Data("kite-test-dia-safe-storage".utf8)) ?? Data()
            let dia = support.appendingPathComponent("Dia/User Data/Default")
            let walExpected = diaFixture(dia, key: diaKey)

            BrowserImport.testRoot = home
            let sources = await background { BrowserImport.sources() }
            let locations = Set(BrowserImport.locations.map(\.key))
            for browser in added {
                let source = sources.first { $0.key == browser.key }
                let profile = browser.profilePrefix.map { "\($0)1234" } ?? "Default"
                check(source?.id == "\(browser.key)/\(profile)" && source?.browser == browser.name && source?.safeStorage == browser.safeStorage
                      && source?.directory.path.hasSuffix("\(browser.path)/\(profile)") == true && !browser.bundleIDs.isEmpty
                      && source?.hasBookmarks == true && source?.hasHistory == true && source?.hasPasswords == browser.secretsReadable
                      && locations.contains(browser.key),
                      "\(browser.name): \(browser.path)/\(profile), “\(browser.safeStorage)” (\(source?.id ?? "not found"))")
            }
            check(sources.filter { $0.key == "atlas" }.count == 1 && sources.first { $0.key == "atlas" }?.hasCookies == false,
                  "ChatGPT Atlas: user- profile only, no passwords or cookies (key out of reach)")
            check(sources.first { $0.key == "mullvad" }.map { $0.id == "mullvad/p1.default" && $0.browser == "Mullvad Browser" } == true
                  && locations.contains("mullvad"), "Mullvad Browser (Firefox family)")
            check(sources.first { $0.id == "firefox/e1.default-esr" }?.browser == "Firefox ESR", "Firefox ESR recognized")
            let tp = sources.first { $0.key == "safari-tp" }
            check(tp?.engine == .safari && tp?.browser == "Safari Technology Preview" && tp?.hasReadingList == true
                  && tp?.bundleIDs == ["com.apple.SafariTechnologyPreview"]
                  && BrowserImport.safariCookiesFile(tp!).path.contains("Containers/com.apple.SafariTechnologyPreview/"),
                  "Safari Technology Preview: its own folder and container")
            check(sources.first { $0.key == "orion-rc" }?.id == "orion-rc/Defaults" && locations.isSuperset(of: ["orion", "orion-rc", "duckduckgo", "dia"]),
                  "Orion RC and DuckDuckGo listed")
            let browsers = ImportPrompt.installedBrowsers().map(\.key)
            check(browsers.contains("dia") && browsers.contains("orion") && browsers.contains("duckduckgo") && browsers.contains("opera-air")
                  && !browsers.contains("orion-rc") && browsers.last == "safari-tp", "File ▸ Import From uses the same list (\(browsers.count) browsers)")

            // Orion
            let orion = sources.filter { $0.key == "orion" }
            check(orion.map(\.id) == ["orion/Defaults", "orion/AB-12"] && orion.first?.profile == "Personal" && orion.last?.profile == "Work"
                  && orion.first?.hasCookies == true && orion.last?.hasCookies == false, "Orion profiles from the profiles plist")
            if let main = orion.first {
                let read = try? BrowserImport.readBookmarks(main)
                check(read?.bar.count == 2 && read?.links.map(\.url.absoluteString) == ["https://bar.orion.example/", "https://nested.orion.example/",
                      "https://loose.orion.example/", "https://folder.orion.example/"] && read?.others.map(\.title) == ["Bookmarks", "Reading"]
                      && read?.readingList.map(\.0.absoluteString) == ["https://read.orion.example/", "https://read2.orion.example/"],
                      "Orion favourites.plist: bar, folders, loose bookmarks; reading list (\(read?.links.map(\.url.absoluteString) ?? []))")
                var visits: [BrowserImport.Visit] = []
                try? BrowserImport.streamHistory(main) { visits += $0 }
                check(visits.map(\.url) == ["https://new.orion.example/", "https://old.orion.example/"] && visits.first?.count == 3
                      && abs((visits.first?.last ?? 0) - 1_796_126_400) < 1 && abs((visits.last?.last ?? 0) - 1_764_633_600) < 1,
                      "Orion history: text and 2001-based times (\(visits.map { "\($0.url) \($0.last)" }))")
                let counts = await background { BrowserImport.counts(main) }
                check(counts.history == 3 && counts.cookies == 2 && counts.readingList == 2, "Orion counts (\(counts))")
                let cookies = try? BrowserImport.readBinaryCookies(BrowserImport.orionCookiesFile("com.kagi.kagimacOS"))
                check(cookies?.cookies.count == 2, "Orion cookies (WebKit binarycookies)")
                check(ImportEngine.applicable(.readingList, to: main) && !ImportEngine.applicable(.passwords, to: main),
                      "Orion: reading list offered, passwords not")
            }
            if let old = orion.last {
                var visits: [BrowserImport.Visit] = []
                try? BrowserImport.streamHistory(old) { visits += $0 }
                check(visits.map(\.url) == ["https://visits.orion.example/"] && visits.first?.count == 2
                      && abs((visits.first?.last ?? 0) - 1_796_126_400) < 1, "Orion history without per-item times (visits table)")
            }

            // DuckDuckGo
            if let duck = sources.first(where: { $0.key == "duckduckgo" }) {
                let read = try? BrowserImport.readBookmarks(duck)
                check(duck.needsAccess == false && duck.hasHistory == false
                      && read?.links.map(\.url.absoluteString) == ["https://first.ddg.example/", "https://inner.ddg.example/", "https://last.ddg.example/"]
                      && read?.bar.count == 3, "DuckDuckGo Bookmarks.sqlite: order kept, deleted and stub rows skipped")
            } else { check(false, "DuckDuckGo found") }
            BrowserImport.testNoFullDiskAccess = true
            let locked = BrowserImport.sources(only: "duckduckgo").first
            BrowserImport.testNoFullDiskAccess = false
            if let locked {
                let result = Result { try BrowserImport.readBookmarks(locked) }
                if case .failure(BrowserImport.Failure.noAccess) = result, locked.needsAccess { check(true, "DuckDuckGo without Full Disk Access: container left alone") }
                else { check(false, "DuckDuckGo without Full Disk Access: container left alone (\(result))") }
            } else { check(false, "DuckDuckGo listed without Full Disk Access") }

            // Dia's sidebar
            guard let diaSource = sources.first(where: { $0.id == "dia/Default" }) else { check(false, "Dia found"); return }
            check(diaSource.hasSpaces && ImportEngine.applicable(.spaces, to: diaSource), "Dia: spaces offered (tabs.db)")
            let sidebar = try? BrowserImport.readDiaSpaces(diaSource, key: diaKey)
            func urls(_ items: [BrowserImport.Item]) -> [String] {
                items.flatMap { item -> [String] in
                    switch item {
                    case .link(_, let url): return [url.absoluteString]
                    case .folder(let folder): return ["[\(folder.title)]"] + urls(folder.children)
                    }
                }
            }
            let work = sidebar?.spaces.first
            check(sidebar?.favorites.map(\.url.absoluteString) == ["https://fav.dia.example/"]
                  && sidebar?.spaces.map(\.title) == ["Work", "Dia"]
                  && work.map { urls($0.pinned) } == ["https://pinned.dia.example/", "[Projects]", "https://split-a.example/", "https://split-b.example/"]
                      + (walExpected ? ["https://wal.dia.example/"] : [])
                  && { if case .link(let title, _)? = work?.pinned.first { return title == "Mine" }; return false }(),
                  "Dia tabs.db decrypted: favorites, pinned tabs, group, split view, WAL commit (\(sidebar.map { $0.spaces.map { urls($0.pinned) } } ?? []))")
            check(walExpected, "Dia fixture has a WAL with one commit")
            let wrong = Result { try BrowserImport.readDiaSpaces(diaSource, key: Data(repeating: 9, count: 16)) }
            if case .failure(BrowserImport.Failure.message(let text)) = wrong { check(text.contains("decrypted"), "Dia sidebar: wrong key refused") }
            else { check(false, "Dia sidebar: wrong key refused (\(wrong))") }
            BrowserImport.testSafeStorage?["Dia Safe Storage"] = "kite-test-dia-safe-storage"
            let model = BrowserModel(isPrivate: false)
            var options = ImportEngine.Options(sources: [diaSource], types: [.spaces], dataStore: .nonPersistent())
            options.model = model
            let report = await importAll(options)
            check(imported(report, "dia/Default", .spaces) == (walExpected ? 6 : 5) && model.spaces.contains { $0.name == "Work" }
                  && model.favorites.contains { $0.url?.absoluteString == "https://fav.dia.example/" },
                  "Dia spaces imported into Kite (\(report.results.first?.skipped.map(\.1) ?? []))")
            // The import window lists them (each with its app icon when installed, else an initial).
            ImportAssistant.show()
            var state: [String: Any] = [:]
            let end = Date().addingTimeInterval(15)
            while Date() < end {
                if let controller = Onboarding.current { state = await controller.pageState() }
                if !(state["browserKeys"] as? [String] ?? []).isEmpty { break }
                await sleep(0.1)
            }
            let keys = Set(state["browserKeys"] as? [String] ?? [])
            check(keys == locations, "Import window lists all \(locations.count) browsers (\(keys.sorted()))")
            if let folder = LaunchArguments.string("KiteImportScreenshot").map({ URL(fileURLWithPath: $0) }) {
                await sleep(0.5)
                _ = await Onboarding.current?.snapshot(to: folder.appendingPathComponent("import-chooser-all.png"))
            }
            Onboarding.current?.closeNow()
            try? fm.removeItem(at: home)
        }

        func sqlite(_ url: URL, _ sql: String, reserve: Int32? = nil) {
            var db: OpaquePointer?
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else { return }
            defer { sqlite3_close(db) }
            sqlite3_exec(db, "PRAGMA page_size = 4096; PRAGMA journal_mode = DELETE;", nil, nil, nil)
            if var reserve { sqlite3_file_control(db, "main", 38 /* SQLITE_FCNTL_RESERVE_BYTES */, &reserve) }
            sqlite3_exec(db, sql, nil, nil, nil)
        }

        func orionFixture(_ base: URL, fixtures: URL, home: URL) {
            func plist(_ value: Any, _ path: String) {
                let url = base.appendingPathComponent(path)
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0).write(to: url)
            }
            plist(["defaults": ["name": "Personal"], "profiles": [["identifier": "AB-12", "name": "Work"], ["identifier": "../x", "name": "Bad"]]],
                  "profiles")
            func item(_ id: String, _ parent: String?, _ title: String, _ index: Int, url: String? = nil) -> [String: Any] {
                var entry: [String: Any] = ["id": id, "title": title, "type": url == nil ? "folder" : "bookmark", "index": index]
                if let parent { entry["parentId"] = parent }
                if let url { entry["url"] = url }
                return entry
            }
            let items = [item("0", nil, "", 0), item("1", "0", "Favorites", 0), item("2", "0", "Bookmarks", 1),
                         item("a", "1", "Bar", 0, url: "https://bar.orion.example/"), item("f", "1", "Nested", 1),
                         item("b", "f", "In", 0, url: "https://nested.orion.example/"),
                         item("c", "2", "Loose", 0, url: "https://loose.orion.example/"), item("g", "2", "Reading", 1),
                         item("d", "g", "Deep", 0, url: "https://folder.orion.example/"),
                         item("e", "g", "Script", 1, url: "javascript:alert(1)")]
            plist(Dictionary(uniqueKeysWithValues: items.map { ($0["id"] as! String, $0) }), "Defaults/favourites.plist")
            plist([["title": "Read", "url": ["relative": "https://read.orion.example/"]], ["title": "Read 2", "url": "https://read2.orion.example/"],
                   ["title": "Bad", "url": "file:///etc/passwd"]], "Defaults/reading_list.plist")
            // Newer Orion: per-item count and time, as text (UTC) or as seconds since 2001.
            sqlite(base.appendingPathComponent("Defaults/history"), """
                CREATE TABLE history_items (ID INTEGER PRIMARY KEY, URL TEXT, TITLE TEXT, VISIT_COUNT INTEGER, LAST_VISIT_TIME);
                CREATE TABLE visits (ID INTEGER PRIMARY KEY, HISTORY_ITEM_ID INTEGER, VISIT_TIME);
                INSERT INTO history_items VALUES (1, 'https://new.orion.example/', 'New', 3, '2026-12-01 12:00:00');
                INSERT INTO history_items VALUES (2, 'https://old.orion.example/', 'Old', 1, 786326400);
                INSERT INTO history_items VALUES (3, 'orion://settings', 'Settings', 1, 786326400);
                """)
            // Older Orion: only the visits table has times.
            sqlite(base.appendingPathComponent("AB-12/history"), """
                CREATE TABLE history_items (ID INTEGER PRIMARY KEY, URL TEXT, TITLE TEXT);
                CREATE TABLE visits (ID INTEGER PRIMARY KEY, HISTORY_ITEM_ID INTEGER, VISIT_TIME);
                INSERT INTO history_items VALUES (1, 'https://visits.orion.example/', 'Visits');
                INSERT INTO visits VALUES (1, 1, '2026-11-01 00:00:00'), (2, 1, '2026-12-01 12:00:00');
                """)
            let cookies = fixtures.appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies")
            let target = BrowserImport.orionCookiesFile("com.kagi.kagimacOS").path.replacingOccurrences(of: BrowserImport.home.path, with: home.path)
            try? FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try? FileManager.default.copyItem(atPath: cookies.path, toPath: target)
        }

        func duckDuckGoFixture(_ url: URL) {
            sqlite(url, """
                CREATE TABLE ZBOOKMARKENTITY (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZISFOLDER INTEGER,
                    ZISPENDINGDELETION INTEGER, ZISSTUB INTEGER, ZPARENT INTEGER, Z_FOK_PARENT INTEGER, ZMODIFIEDAT TIMESTAMP,
                    ZTITLE VARCHAR, ZURL VARCHAR, ZUUID VARCHAR);
                INSERT INTO ZBOOKMARKENTITY (Z_PK, ZISFOLDER, ZPARENT, Z_FOK_PARENT, ZTITLE, ZURL, ZUUID) VALUES
                    (1, 1, NULL, NULL, 'Root', NULL, 'bookmarks_root'),
                    (2, 1, NULL, NULL, 'Favorites', NULL, 'favorites_root'),
                    (3, 0, 1, 3, 'Last', 'https://last.ddg.example/', 'u3'),
                    (4, 0, 1, 1, 'First', 'https://first.ddg.example/', 'u4'),
                    (5, 1, 1, 2, 'Folder', NULL, 'u5'),
                    (6, 0, 5, 1, 'Inner', 'https://inner.ddg.example/', 'u6');
                INSERT INTO ZBOOKMARKENTITY (Z_PK, ZISFOLDER, ZISPENDINGDELETION, ZPARENT, Z_FOK_PARENT, ZTITLE, ZURL, ZUUID) VALUES
                    (7, 0, 1, 1, 4, 'Deleted', 'https://deleted.ddg.example/', 'u7');
                INSERT INTO ZBOOKMARKENTITY (Z_PK, ZISFOLDER, ZISSTUB, ZPARENT, Z_FOK_PARENT, ZTITLE, ZURL, ZUUID) VALUES
                    (8, 0, 1, 1, 5, 'Stub', 'https://stub.ddg.example/', 'u8');
                """)
        }

        /// Dia's tabs.db, encrypted like Dia does (see DiaDatabase), plus a WAL whose one commit
        /// adds a pinned tab. Returns whether the WAL was made.
        func diaFixture(_ profile: URL, key: Data) -> Bool {
            let fm = FileManager.default
            let scratch = profile.deletingLastPathComponent().appendingPathComponent("plain-tabs.db")
            sqlite(scratch, """
                CREATE TABLE nodes (id INTEGER PRIMARY KEY, kind TEXT, entity_id TEXT, parent_id INTEGER, space_id TEXT, "order" REAL, deleted_at REAL);
                CREATE TABLE tab_groups (id TEXT, node_id INTEGER, title TEXT, icon TEXT, theme TEXT);
                CREATE TABLE content_panes (id TEXT PRIMARY KEY, node_id INTEGER, custom_title TEXT);
                CREATE TABLE web_contents (id INTEGER PRIMARY KEY, content_pane_id TEXT, url TEXT, title TEXT);
                CREATE TABLE spaces (id TEXT, title TEXT, theme TEXT, creation_date REAL);
                INSERT INTO spaces VALUES ('s2', '', 'blue', 2), ('s1', 'Work', 'red', 1);
                INSERT INTO nodes VALUES (1, 'favorites', NULL, NULL, 's1', 0, NULL), (2, 'tab', NULL, 1, 's1', 0, NULL),
                    (3, 'content_pane', 'p3', 2, 's1', 0, NULL),
                    (10, 'pinned_container', NULL, NULL, 's1', 1, NULL), (11, 'tab', NULL, 10, 's1', 1, NULL),
                    (12, 'content_pane', 'p12', 11, 's1', 0, NULL), (13, 'group', 'g13', 10, 's1', 2, NULL),
                    (14, 'tab', NULL, 13, 's1', 0, NULL), (15, 'content_pane', 'p15', 14, 's1', 0, NULL),
                    (16, 'content_pane', 'p16', 14, 's1', 1, NULL), (17, 'tab', NULL, 10, 's1', 3, 5),
                    (171, 'content_pane', 'p17', 17, 's1', 0, NULL),
                    (20, 'pinned_container', NULL, NULL, 's2', 0, NULL), (21, 'tab', NULL, 20, 's2', 0, NULL),
                    (22, 'content_pane', 'p22', 21, 's2', 0, NULL),
                    (30, 'window', NULL, NULL, 's1', 0, NULL), (31, 'tab', NULL, 30, 's1', 0, NULL),
                    (32, 'content_pane', 'p32', 31, 's1', 0, NULL);
                INSERT INTO tab_groups VALUES ('g13', NULL, 'Projects', '{"emoji":"📁"}', 'red');
                INSERT INTO content_panes VALUES ('p3', 3, NULL), ('p12', 12, 'Mine'), ('p15', 15, ''), ('p16', NULL, NULL),
                    ('p17', 171, NULL), ('p22', 22, NULL), ('p32', 32, NULL);
                INSERT INTO web_contents VALUES (1, 'p12', 'https://old.example/', 'Old'), (2, 'p3', 'https://fav.dia.example/', 'Fav'),
                    (3, 'p12', 'https://pinned.dia.example/', 'Pinned'), (4, 'p15', 'https://split-a.example/', 'A'),
                    (5, 'p16', 'https://split-b.example/', 'B'), (6, 'p17', 'https://deleted.example/', 'Gone'),
                    (7, 'p22', 'https://second.dia.example/', 'Second'), (8, 'p32', 'https://open.example/', 'Open');
                """, reserve: 80)
            let v1 = [UInt8]((try? Data(contentsOf: scratch)) ?? Data())
            check(v1.count >= 4096 && v1[20] == 80, "Dia fixture pages keep 80 reserved bytes")
            sqlite(scratch, """
                INSERT INTO nodes VALUES (18, 'tab', NULL, 10, 's1', 4, NULL), (19, 'content_pane', 'p19', 18, 's1', 0, NULL);
                INSERT INTO content_panes VALUES ('p19', 19, NULL);
                INSERT INTO web_contents VALUES (9, 'p19', 'https://wal.dia.example/', 'WAL');
                """)
            let v2 = [UInt8]((try? Data(contentsOf: scratch)) ?? Data())
            try? fm.removeItem(at: scratch)
            guard v1.count >= 4096, v1[20] == 80 else { return false }
            let salt = (0..<16).map { _ in UInt8.random(in: 0...255) }
            let key = DiaDatabase.key(root: key, label: "profile/Default/tabs")
            guard let mac = DiaDatabase.macKey(key, salt: salt) else { return false }
            func encrypt(_ plain: [UInt8]) -> [UInt8] {
                var out: [UInt8] = []
                for n in 1...(plain.count / 4096) {
                    let page = Array(plain[(n - 1) * 4096 ..< n * 4096])
                    let start = n == 1 ? 16 : 0
                    let body = Array(page[start..<4016])
                    let iv = (0..<16).map { _ in UInt8.random(in: 0...255) }
                    var cipher = [UInt8](repeating: 0, count: body.count)
                    var moved = 0
                    let keyBytes = [UInt8](key)
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0, keyBytes, keyBytes.count, iv, body, body.count,
                            &cipher, cipher.count, &moved)
                    var signed = Data(cipher + iv)
                    withUnsafeBytes(of: UInt32(n).littleEndian) { signed.append(contentsOf: $0) }
                    let tag = [UInt8](Data(HMAC<SHA512>.authenticationCode(for: signed, using: SymmetricKey(data: mac))))
                    out += (n == 1 ? salt : []) + cipher + iv + tag
                }
                return out
            }
            let main = encrypt(v1), next = encrypt(v2)
            try? fm.createDirectory(at: profile, withIntermediateDirectories: true)
            try? Data(main).write(to: profile.appendingPathComponent("tabs.db"))
            // WAL: header, then the changed pages of v2; the last frame commits v2's page count.
            func be(_ value: UInt32) -> [UInt8] { [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)] }
            func checksum(_ bytes: [UInt8], _ start: (UInt32, UInt32)) -> (UInt32, UInt32) {
                var (s0, s1) = start
                var i = 0
                while i + 8 <= bytes.count {
                    let a = UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24
                    let b = UInt32(bytes[i + 4]) | UInt32(bytes[i + 5]) << 8 | UInt32(bytes[i + 6]) << 16 | UInt32(bytes[i + 7]) << 24
                    s0 = s0 &+ a &+ s1
                    s1 = s1 &+ b &+ s0
                    i += 8
                }
                return (s0, s1)
            }
            let walSalt = (0..<8).map { _ in UInt8.random(in: 0...255) }
            var header = be(0x377F_0682) + be(3_007_000) + be(4096) + be(0) + walSalt
            var sum = checksum(header, (0, 0))
            header += be(sum.0) + be(sum.1)
            var wal = header
            let count = next.count / 4096
            let changed = (1...count).filter { n in n * 4096 > v1.count || v1[(n - 1) * 4096 ..< n * 4096] != v2[(n - 1) * 4096 ..< n * 4096] }
            for (index, n) in changed.enumerated() {
                let page = Array(next[(n - 1) * 4096 ..< n * 4096])
                let first = be(UInt32(n)) + be(index == changed.count - 1 ? UInt32(count) : 0)
                sum = checksum(first, sum)
                sum = checksum(page, sum)
                wal += first + walSalt + be(sum.0) + be(sum.1) + page
            }
            try? Data(wal).write(to: profile.appendingPathComponent("tabs.db-wal"))
            return !changed.isEmpty
        }

        /// Chrome 15x: a signed-in account's bookmarks live in AccountBookmarks; encrypted copies
        /// (EncryptedBookmarks2…) sit next to the plain files, or alone.
        func chromeBookmarkFiles(_ temp: URL) {
            let fm = FileManager.default
            let folder = temp.appendingPathComponent("chrome-158")
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
            func json(_ bar: [(String, String)], _ other: [(String, String)]) -> Data {
                func node(_ link: (String, String)) -> [String: Any] { ["type": "url", "name": link.0, "url": link.1] }
                let roots: [String: Any] = [
                    "bookmark_bar": ["type": "folder", "name": "Bookmarks bar", "children": bar.map(node)],
                    "other": ["type": "folder", "name": "Other bookmarks", "children": other.map(node)],
                    "synced": ["type": "folder", "name": "Mobile bookmarks", "children": [Any]()]]
                return (try? JSONSerialization.data(withJSONObject: ["version": 1, "roots": roots])) ?? Data()
            }
            let source = BrowserImport.Source(id: "chrome/Test", browser: "Google Chrome", profile: "Test", engine: .chromium,
                                              directory: folder, hasBookmarks: true, hasHistory: false, needsAccess: false,
                                              key: "chrome", safeStorage: "Chrome Safe Storage")
            try? json([("Account", "https://account.example/")], [("Account other", "https://account-other.example/")]).write(to: file("AccountBookmarks"))
            try? json([("Local", "https://local.example/")], [("Local other", "https://local-other.example/")]).write(to: file("Bookmarks"))
            let both = try? BrowserImport.readBookmarks(source)
            check(both?.links.map(\.url.absoluteString) == ["https://account.example/", "https://local.example/",
                                                            "https://account-other.example/", "https://local-other.example/"]
                  && both?.others.count == 1, "Chrome: AccountBookmarks and Bookmarks both read, same-named folders merged")
            try? fm.removeItem(at: file("Bookmarks"))
            check((try? BrowserImport.readBookmarks(source))?.count == 2, "Chrome: AccountBookmarks alone (signed in, nothing local)")

            // Only encrypted copies (Chrome 15x "v11"): reported with the HTML export as the way out.
            try? fm.removeItem(at: file("AccountBookmarks"))
            try? (Data("v11".utf8) + Data(repeating: 7, count: 32)).write(to: file("EncryptedBookmarks2"))
            let encrypted = Result { try BrowserImport.readBookmarks(source) }
            if case .failure(BrowserImport.Failure.message(let text)) = encrypted {
                check(text.contains("encrypted") && text.contains("Export bookmarks"), "encrypted-only Chrome bookmarks: export hint")
            } else { check(false, "encrypted-only Chrome bookmarks: export hint (\(encrypted))") }

            // A folder macOS won't open (macOS 27 protects browsers' data): no access, not "no bookmarks".
            try? json([("Local", "https://local.example/")], []).write(to: file("Bookmarks"))
            try? fm.setAttributes([.posixPermissions: 0], ofItemAtPath: file("Bookmarks").path)
            defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file("Bookmarks").path) }
            let locked = Result { try BrowserImport.readBookmarks(source) }
            if case .failure(BrowserImport.Failure.noAccess) = locked { check(true, "unreadable Bookmarks → no access") }
            else { check(false, "unreadable Bookmarks → no access (\(locked))") }
            check(BrowserImport.message(for: BrowserImport.Failure.noAccess, source: source).contains("Full Disk Access"),
                  "no access to Chrome's data → Full Disk Access hint")
        }

        /// Files written by Chrome 158.0.8127.108 itself (a throwaway profile, two bookmarks made
        /// through chrome://bookmarks): the plain Bookmarks next to the encrypted ("v11") copy.
        func chrome158(_ fixtures: URL) {
            let folder = fixtures.appendingPathComponent("chrome-158")
            let source = BrowserImport.Source(id: "chrome/158", browser: "Google Chrome", profile: "158", engine: .chromium,
                                              directory: folder, hasBookmarks: true, hasHistory: false, needsAccess: false, key: "chrome")
            let read = try? BrowserImport.readBookmarks(source)
            check(read?.links.map(\.url.absoluteString) == ["https://bar-site.example/", "https://other-site.example/"]
                  && read?.bar.count == 1, "Chrome 158's own files: bar and other bookmarks read")
        }

        /// Vertical layout: imported bookmarks become favorites with their sites' icons.
        func favoritesAndIcons() {
            let model = BrowserModel(isPrivate: false)
            let links = (1...8).map { (title: "Site \($0)", url: URL(string: "https://site\($0).example/")!) }
            check(ImportEngine.addFavorites(links, to: model) == 8 && model.favorites.count == 8
                  && model.favorites.allSatisfy { $0.kind == .favorite }, "8 bookmarks become favorites")
            check(ImportEngine.addFavorites([(title: "More", url: URL(string: "https://more.example/")!)], to: model) == 0
                  && model.favorites.count == 8, "favorites already there: none added")
            // An icon from another browser (any image format) is stored like a fetched one.
            let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
                NSColor.systemOrange.setFill(); rect.fill(); return true
            }
            let host = "icon-\(UUID().uuidString.prefix(8).lowercased()).example"
            let png = image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }
            check(!FaviconStore.hasStoredIcon(host: host) && png.map { FaviconStore.storeImported($0, host: host) } == true
                  && FaviconStore.hasStoredIcon(host: host), "imported icon stored")
            FaviconStore.shared.iconsImported()
            check(FaviconStore.shared.cachedIcon(for: URL(string: "https://\(host)/page")) != nil, "imported icon shown for its site")
            check(!FaviconStore.storeImported(Data("not an image".utf8), host: "bad.example"), "a non-image isn't stored")
        }

        func primitives() {
            // LZ4 block: literals "abcd", match offset 4 length 8 → "abcd" * 3.
            let block: [UInt8] = [0x44, 0x61, 0x62, 0x63, 0x64, 0x04, 0x00, 0x00]
            check(ImportCrypto.lz4Block(block[...], size: 12).map { String(decoding: $0, as: UTF8.self) } == "abcdabcdabcd",
                  "LZ4 block with an overlapping match")
            check(ImportCrypto.lz4Block([0x10, 0x61, 0xFF, 0xFF][...], size: 100) == nil, "LZ4 rejects a bad offset")
            // Chrome 15x's "v11" values use a key Kite doesn't have: undecryptable, never their ciphertext as the value.
            let v11 = Data("v11".utf8) + Data("0123456789abcdef".utf8)
            check(ImportCrypto.chromiumDecrypt(v11, key: Data(repeating: 1, count: 16)) == nil
                  && ImportCrypto.chromiumDecrypt(Data("plain".utf8), key: Data(repeating: 1, count: 16)) == Data("plain".utf8),
                  "Chromium: a v11 value is undecryptable, an unprefixed one is plain text")
            check(DER.parse(Data([0x30, 0x05, 0x06, 0x03, 0x2A, 0x86, 0x48]))?[0]?.oid == "1.2.840", "DER OID")
            check(DER.parse(Data([0x30, 0x84, 0xFF, 0xFF, 0xFF, 0xFF])) == nil, "DER rejects oversized lengths")
            check((try? BrowserImport.parseBinaryCookies(Data("cook\u{0}\u{0}\u{0}\u{9}".utf8))) == nil, "binarycookies rejects a truncated file")
            let prefs = BrowserImport.parsePrefsJS("user_pref(\"a.b\", \"x, \\\"y\\\"\");\nuser_pref(\"n\", 3);\nuser_pref(\"t\", true);")
            check(prefs["a.b"] as? String == "x, \"y\"" && (prefs["n"] as? NSNumber)?.intValue == 3 && (prefs["t"] as? NSNumber)?.boolValue == true,
                  "prefs.js parser")
            check(BrowserImport.searchEngine(matching: "https://duckduckgo.com/?q={searchTerms}") == .duckduckgo
                  && BrowserImport.searchEngine(matching: "Ecosia") == nil, "search engine matching")
            // Snappy: literal "ab", then a 2-byte-offset copy (offset 2, length 6) → "abababab".
            check(Snappy.decompress([8, 0x04, 0x61, 0x62, 0x16, 0x02, 0x00]).map { String(decoding: $0, as: UTF8.self) } == "abababab",
                  "Snappy literal + overlapping copy")
            check(Snappy.decompress([8, 0x16, 0x09, 0x00]) == nil && Snappy.decompress([200, 0x04, 0x61, 0x62]) == nil,
                  "Snappy rejects a copy before the data and a short output")
            check(LevelDB.entries([0x00, 0x02, 0x01, 0x61, 0x62, 0x78, 0x01, 0x01, 0x01, 0x63, 0x79, 0, 0, 0, 0, 1, 0, 0, 0])
                    .map { String(decoding: $0.0, as: UTF8.self) + "=" + String(decoding: $0.1, as: UTF8.self) } == ["ab=x", "ac=y"],
                  "LevelDB block: prefix-compressed keys")
            check(BrowserImport.normalizedOrigin("https://Example.com/") == "https://example.com"
                  && BrowserImport.normalizedOrigin("https://a.example/^0https://b.example") == nil
                  && BrowserImport.normalizedOrigin("chrome-extension://abc") == nil, "localStorage origins: storage keys, partitions, schemes")
        }

        func discovery(_ sources: [BrowserImport.Source]) {
            let ids = sources.map(\.id)
            let expected = ["chrome/Default", "chrome/Profile 1", "brave/Default", "arc/Default",
                            "firefox/abcd1234.default-release", "firefox/efgh5678.dev-edition-default",
                            "zen/zzzz.Default (release)", "safari/Default"]
            check(ids == expected, "discovers 8 profiles in order (\(ids.joined(separator: ", ")))")
            let chrome = sources.first { $0.id == "chrome/Default" }
            check(chrome?.displayName == "Google Chrome (Work)" && chrome?.hasPasswords == true && chrome?.hasCookies == true
                  && chrome?.safeStorage == "Chrome Safe Storage", "Chrome profile name from Local State, data found")
            check(sources.first { $0.id == "chrome/Profile 1" }?.hasPasswords == false, "Chrome Personal has bookmarks only")
            check(sources.first { $0.id == "brave/Default" }?.displayName == "Brave", "single profile: browser name only")
            check(sources.first { $0.id == "firefox/efgh5678.dev-edition-default" }?.browser == "Firefox Developer Edition",
                  "Firefox Developer Edition recognized")
            check(sources.first { $0.id == "zen/zzzz.Default (release)" }?.browser == "Zen", "Zen (Firefox family)")
            let safari = sources.first { $0.id == "safari/Default" }
            check(safari?.needsAccess == false && safari?.hasCookies == true, "Safari readable (fixture)")
        }

        func counting(_ sources: [BrowserImport.Source]) async {
            let all = await background { sources.map { BrowserImport.counts($0) } }
            func counts(_ id: String) -> BrowserImport.Counts? { sources.firstIndex { $0.id == id }.map { all[$0] } }
            let chrome = counts("chrome/Default")
            check(chrome?.bookmarks == 4 && chrome?.history == 2 && chrome?.passwords == 6 && chrome?.cookies == 5,
                  "Chrome counts: 4 bookmarks, 2 history, 6 password rows, 5 live cookies (\(String(describing: chrome)))")
            let firefox = counts("firefox/abcd1234.default-release")
            check(firefox?.bookmarks == 3 && firefox?.history == 2 && firefox?.passwords == 2 && firefox?.cookies == 4
                  && firefox?.needsPrimaryPassword == false, "Firefox counts (\(String(describing: firefox)))")
            check(counts("firefox/efgh5678.dev-edition-default")?.needsPrimaryPassword == true, "Developer Edition needs its primary password")
            let safari = counts("safari/Default")
            check(safari?.bookmarks == 3 && safari?.readingList == 2 && safari?.history == 2 && safari?.cookies == 2,
                  "Safari counts (\(String(describing: safari)))")
            check(counts("arc/Default")?.bookmarks == 4, "Arc sidebar counted as 4 bookmarks")
            if let dev = sources.first(where: { $0.id == "firefox/efgh5678.dev-edition-default" }) {
                let results = await background {
                    (BrowserImport.checkFirefoxPrimaryPassword(dev, "wrong"), BrowserImport.checkFirefoxPrimaryPassword(dev, "kite-primary"))
                }
                check(!results.0 && results.1, "primary password: wrong one refused, right one accepted (legacy 3DES key4.db)")
            }
        }

        func settingsReaders(_ sources: [BrowserImport.Source]) {
            func read(_ id: String) -> BrowserImport.ImportedSettings? {
                sources.first { $0.id == id }.flatMap { try? BrowserImport.readSettings($0) }
            }
            let brave = read("brave/Default")
            check(brave?.searchEngine == .brave && brave?.showBookmarksBar == false,
                  "Brave settings: Brave Search default, bar hidden")
            // The fixture has Brave's vertical tabs on: Kite has no such option (Brave's horizontal strip).
            if let brave {
                let report = ImportEngine.applySettings(brave, write: false)
                check(!(report.applied + report.notApplied).contains { $0.lowercased().contains("vertical") },
                      "Brave's vertical tabs setting isn't imported (\(report.applied))")
            }
            let firefox = read("firefox/abcd1234.default-release")
            check(firefox?.searchEngine == .bing && firefox?.restoreSession == true && firefox?.showBookmarksBar == true
                  && firefox?.searchSuggestions == true
                  && firefox?.homePage == "https://ff-home.example/" && firefox?.downloadFolder == "/Users/test/FF \"Downloads\"",
                  "Firefox settings (search.json.mozlz4 engine, prefs.js)")
            let safari = read("safari/Default")
            check(safari?.searchEngine == nil && safari?.unknownSearchEngine == "Ecosia" && safari?.restoreSession == false
                  && safari?.showBookmarksBar == false && safari?.searchSuggestions == false && safari?.homePage == "https://safari-home.example/",
                  "Safari settings (container plist, unknown engine reported)")
        }

        func localStorageReaders(_ sources: [BrowserImport.Source]) {
            guard let chrome = sources.first(where: { $0.id == "chrome/Default" }),
                  let firefox = sources.first(where: { $0.id == "firefox/abcd1234.default-release" }) else { return }
            let all = (try? BrowserImport.readChromiumLocalStorage(chrome.directory.appendingPathComponent("Local Storage/leveldb"))) ?? []
            let accounts = all.first { $0.origin == "https://accounts.example.com" }?.items ?? [:]
            check(accounts == ["token": "tok-123", "ünï": "välue 🔑"],
                  "Chrome localStorage: .ldb + .log merged, newest wins, deletion honored, UTF-16 key/value (\(accounts))")
            check(all.map(\.origin) == ["https://accounts.example.com", "https://unrelated.example"], "Chrome localStorage: partitioned key skipped")
            let signedIn = (try? BrowserImport.readLocalStorage(chrome, sites: ["example.com"])) ?? []
            check(signedIn.map(\.origin) == ["https://accounts.example.com"], "only sites with an imported sign-in are taken")
            let ff = (try? BrowserImport.readFirefoxLocalStorage(firefox.directory.appendingPathComponent("storage/default"))) ?? []
            let items = ff.first?.items ?? [:]
            check(ff.count == 1 && items["session"] == "ff-ls-1" && items["big"] == String(repeating: "abc", count: 100) && items["wide"] == "wïde ✓",
                  "Firefox LSNG: UTF-8, Snappy and UTF-16 values; container skipped (\(ff.map(\.origin)))")
        }

        /// What a page of `origin` sees in localStorage of `store`.
        func storedItems(_ origin: String, store: WKWebsiteDataStore) async -> [String: String] {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = store
            let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 16, height: 16), configuration: configuration)
            view.loadHTMLString("<!doctype html><title>t</title>", baseURL: URL(string: origin + "/"))
            let end = Date().addingTimeInterval(5)
            while Date() < end, view.isLoading || view.url?.host != URL(string: origin)?.host { await sleep(0.05) }
            let json: String = await withCheckedContinuation { continuation in
                view.evaluateJavaScript("JSON.stringify(Object.fromEntries(Object.entries(localStorage)))") { value, _ in
                    continuation.resume(returning: value as? String ?? "{}")
                }
            }
            return (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: String] ?? [:]
        }

        func importAll(_ options: ImportEngine.Options) async -> ImportEngine.Report {
            let engine = ImportEngine(options)
            var steps = 0
            engine.onProgress = { _, _ in steps += 1 }
            let report = await withCheckedContinuation { continuation in
                engine.start { continuation.resume(returning: $0) }
            }
            await sleep(0.1)
            check(steps > 0, "progress reported (\(steps) updates)")
            return report
        }

        func imported(_ report: ImportEngine.Report, _ id: String, _ type: ImportDataType) -> Int? {
            report.result(id)?.imported.first { $0.0 == type }?.1
        }

        func firstRun(_ report: ImportEngine.Report, store: WKWebsiteDataStore, model: BrowserModel) async {
            for result in report.results {
                for (type, reason) in result.skipped { log.append("       skipped \(result.source.id) \(type.rawValue): \(reason)") }
            }
            // Bookmarks
            let bookmarks = BookmarkStore.shared
            let urls = ["https://example.com/", "https://news.example/a", "https://news.example/b", "https://other.example/",
                        "https://personal.example/", "https://brave.example/", "https://mail.arc.example/", "https://docs.arc.example/",
                        "https://proj.arc.example/1", "https://home.arc.example/", "https://www.mozilla.org/", "https://developer.mozilla.org/",
                        "https://unfiled.example/", "https://devedition.example/", "https://zen.example/", "https://www.apple.com/",
                        "https://webkit.org/", "https://menu.example/"]
            let missing = urls.filter { !bookmarks.isBookmarked(URL(string: $0)) }
            check(missing.isEmpty && bookmarks.all().count == urls.count,
                  "18 bookmarks merged, no duplicates, no javascript: (\(bookmarks.all().count); missing \(missing))")
            check(bookmarks.bar.children?.first?.url?.absoluteString == "https://example.com/", "empty bar takes Chrome’s bar")
            let barFolders = bookmarks.bar.children?.filter(\.isFolder).map(\.title) ?? []
            check(barFolders.contains("Imported from Google Chrome (Personal)") && barFolders.contains("Imported from Brave")
                  && barFolders.contains("Imported from Safari"), "later profiles go into “Imported from …” folders")
            check(bookmarks.other.children?.contains { $0.title == "Imported from Google Chrome (Work)" } == true,
                  "Chrome’s other bookmarks in Other Bookmarks")
            check(imported(report, "brave/Default", .bookmarks) == 1, "Brave: duplicate bookmark skipped")
            // Reading list
            check(ReadingList.shared.contains(URL(string: "https://read.example/1")) && ReadingList.shared.contains(URL(string: "https://read.example/2"))
                  && imported(report, "safari/Default", .readingList) == 2, "Safari reading list (2)")
            // History
            let history = historyRows()
            check(history.count == 6, "6 history pages merged (\(history.keys.sorted()))")
            check(history["https://example.com/"] == 5 && history["https://news.example/a"] == 3 && history["https://www.apple.com/"] == 4
                  && history["https://ff-only.example/page"] == 1, "visit counts kept, fragment removed, chrome:// and hidden skipped")
            // Passwords
            let expected: [(String, String, String)] = [
                ("https://accounts.example.com", "alice", "s3cret-Alice!"), ("https://shop.example", "bob", "pässwörd ü 🔑"),
                ("http://legacy.example:8080", "eve", "plain-http"), ("https://mail.example", "carol", "c4rol-mail"),
                ("https://brave-only.example", "ivan", "iv@n-brave"), ("https://forum.example.net", "frank", "Fr4nk!"),
                ("https://wiki.example.org", "grace", "gr@ce"), ("https://dev.example.com", "heidi", "h31di-dev"),
            ]
            let passwords = PasswordStore.shared
            let logins = expected.compactMap { entry in SiteOrigin(string: entry.0).map { Login(origin: $0, username: entry.1) } }
            let secrets = await withCheckedContinuation { continuation in
                passwords.whenLoaded { passwords.passwords(for: logins) { continuation.resume(returning: $0) } }
            }
            for (index, entry) in expected.enumerated() {
                check(secrets[logins[index]] == entry.2, "password \(entry.1) @ \(entry.0)")
            }
            check(passwords.logins.count == 8 && report.passwordsAdded == 8,
                  "8 passwords added, android/federated/blocked rows skipped (\(passwords.logins.count), report \(report.passwordsAdded))")
            check(report.passwordsOlderCopies == 1, "Brave’s older copy of alice’s login lost to Chrome’s newer one")
            check(report.neverSaved == 1 && passwords.isNeverSaved(SiteOrigin(string: "https://never.example")!),
                  "Chrome’s “never save” site imported")
            check(imported(report, "chrome/Default", .passwords) == 4 && imported(report, "brave/Default", .passwords) == 1
                  && imported(report, "firefox/abcd1234.default-release", .passwords) == 2
                  && imported(report, "firefox/efgh5678.dev-edition-default", .passwords) == 1, "passwords attributed per profile (4+1+2+1)")
            check(report.result("safari/Default")?.skipped.contains { $0.0 == .passwords } == true && report.safariPasswordsNeedExport,
                  "Safari passwords: export guidance")
            // Cookies (non-persistent test store)
            let cookies = await withCheckedContinuation { continuation in
                store.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
            }
            func cookie(_ domain: String, _ name: String) -> HTTPCookie? { cookies.first { $0.domain == domain && $0.name == name } }
            // The fixtures expire in 2031; WebKit caps cookie lifetimes at 400 days (like Chrome).
            let y2031 = Date(timeIntervalSince1970: 1_924_992_000)
            let cap = Date(timeIntervalSinceNow: 400 * 86_400)
            func expires(_ c: HTTPCookie?) -> Bool {
                c?.expiresDate.map { abs($0.timeIntervalSince(y2031)) < 2 || abs($0.timeIntervalSince(cap)) < 120 } ?? false
            }
            /// No SameSite attribute: WebKit reports nil or "none".
            func noSameSite(_ c: HTTPCookie?) -> Bool { c?.sameSitePolicy == nil || c?.sameSitePolicy?.rawValue == "none" }
            check(cookies.count == 9 && report.cookiesAdded == 9,
                  "9 cookies imported (\(cookies.count): \(cookies.map { "\($0.domain) \($0.name)" }.sorted()))")
            let sid = cookie(".example.com", "SID")
            check(sid?.value == "sid-123" && sid?.isSecure == true && sid?.isHTTPOnly == true && sid?.sameSitePolicy == .sameSiteLax
                  && expires(sid) && sid?.path == "/", "Chrome v24 cookie: host hash stripped, Secure, HttpOnly, SameSite=Lax, expiry")
            let gaps = cookie("accounts.example.com", "__Host-GAPS")
            check(gaps?.value == "gaps-xyz" && gaps?.sameSitePolicy == .sameSiteStrict && gaps?.isHTTPOnly == true,
                  "Chrome host-only __Host- cookie, SameSite=Strict")
            let pref = cookie(".example.com", "pref")
            check(pref?.value == "dark" && pref?.isSessionOnly == true && pref?.isSecure == false && noSameSite(pref),
                  "Chrome session cookie stays a session cookie")
            let legacy = cookie("plain.example", "legacy")
            check(legacy?.value == "plain-value" && legacy?.path == "/app" && legacy?.isSecure == true, "Chrome unencrypted value, path kept")
            check(cookie(".example.com", "old") == nil && cookie(".partitioned.example", "chip") == nil, "expired and partitioned cookies skipped")
            let brave = cookie("brave-only.example", "b")
            check(brave?.value == "brave-cookie" && brave?.sameSitePolicy == .sameSiteStrict, "Brave pre-v24 cookie schema decrypted")
            check(sid?.value != "brave-sid" && report.cookiesFromAnotherBrowser == 2,
                  "example.com sign-in taken from Chrome only (Brave’s and Firefox’s skipped)")
            let ff = cookie(".example.org", "ff_session")
            check(ff?.value == "ffs-1" && ff?.isHTTPOnly == true && ff?.sameSitePolicy == .sameSiteLax && expires(ff), "Firefox cookie attributes")
            let ms = cookie("www.example.org", "ms")
            check(ms?.value == "millis" && ms?.path == "/docs" && expires(ms) && ms?.sameSitePolicy == .sameSiteStrict,
                  "Firefox millisecond expiry, host-only, SameSite=Strict")
            check(cookie(".example.org", "container") == nil && cookie(".expired.example", "x") == nil,
                  "Firefox container and expired cookies skipped")
            let safari = cookie(".apple-test.example", "s_sess")
            check(safari?.value == "safari-1" && safari?.isSecure == true && safari?.isHTTPOnly == true && expires(safari),
                  "Safari binarycookies: Secure + HttpOnly, expiry")
            check(cookie("webkit.example", "wk")?.path == "/path" && cookie(".old.example", "gone") == nil,
                  "Safari host-only cookie; expired skipped")
            // Settings (described, not written: the test must not touch the user's defaults)
            let plan = report.settingsPlan
            check(report.settingsSource == "Google Chrome (Work)" && plan?.searchEngine == .duckduckgo && plan?.restoreSession == true
                  && plan?.showBookmarksBar == true && plan?.searchSuggestions == false && plan?.siteZoom["zoom.example"] == 1.2,
                  "settings from the first profile: DuckDuckGo, restore, bookmarks bar, suggestions off, site zoom")
            check(report.settingsApplied.count == 5 && report.settingsNotApplied.count == 3,
                  "settings: 5 mapped, 3 without a Kite equivalent (\(report.settingsNotApplied))")
            // Arc spaces
            let work = model.spaces.first { $0.name == "Work" }
            check(model.favorites.map { $0.url?.absoluteString } == ["https://mail.arc.example/"], "Arc favorite → Kite favorite")
            check(work?.icon == "💼" && work?.pinned.count == 2 && work?.folders.first?.name == "Projects"
                  && work?.pinned.last?.folderID == work?.folders.first?.id && work?.pinned.first?.kind == .pinned,
                  "Arc space Work: pinned tab + folder Projects")
            check(model.spaces.first { $0.name == "Home" }?.pinned.first?.url?.absoluteString == "https://home.arc.example/"
                  && model.currentSpaceIndex == 0, "Arc space Home; current space unchanged")
            check(imported(report, "arc/Default", .spaces) == 4, "4 Arc tabs imported")
            // Site data of signed-in sites (localStorage), into the same (test) store as the cookies.
            check(imported(report, "chrome/Default", .siteData) == 1 && imported(report, "firefox/abcd1234.default-release", .siteData) == 1,
                  "site data of signed-in sites: 1 from Chrome, 1 from Firefox")
            let accounts = await storedItems("https://accounts.example.com", store: store)
            check(accounts == ["token": "tok-123", "ünï": "välue 🔑"], "Chrome localStorage readable by the site in Kite (\(accounts))")
            let fox = await storedItems("https://www.example.org", store: store)
            check(fox["session"] == "ff-ls-1" && fox["big"]?.count == 300 && fox["wide"] == "wïde ✓", "Firefox localStorage readable by the site in Kite")
            check(await storedItems("https://unrelated.example", store: store).isEmpty, "no site data for sites without a sign-in")
        }

        func historyRows() -> [String: Int] {
            var rows: [String: Int] = [:]
            var db: OpaquePointer?
            guard sqlite3_open_v2(AppPaths.support.appendingPathComponent("History.sqlite").path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
                sqlite3_close(db); return rows
            }
            defer { sqlite3_close(db) }
            var statement: OpaquePointer?
            sqlite3_prepare_v2(db, "SELECT url, count FROM visits", -1, &statement, nil)
            while sqlite3_step(statement) == SQLITE_ROW {
                rows[String(cString: sqlite3_column_text(statement, 0))] = Int(sqlite3_column_int(statement, 1))
            }
            sqlite3_finalize(statement)
            return rows
        }

        func safariCSV(_ fixtures: URL) async {
            guard let text = try? String(contentsOf: fixtures.appendingPathComponent("Safari Passwords.csv"), encoding: .utf8) else {
                check(false, "Safari CSV fixture"); return
            }
            let result = await withCheckedContinuation { continuation in
                PasswordsPage.importCSV(text) { result, _ in continuation.resume(returning: result as? [String: Any] ?? [:]) }
            }
            check(result["added"] as? Int == 1 && result["skipped"] as? Int == 1, "Safari passwords CSV: 1 added, 1 already imported")
            guard let origin = SiteOrigin(string: "https://bank.example") else { return }
            let secret = await withCheckedContinuation { continuation in
                PasswordStore.shared.password(for: Login(origin: origin, username: "dora")) { continuation.resume(returning: $0) }
            }
            check(secret == "Saf,ari\"pw", "Safari CSV password with comma and quote")
        }

        func secondRun(_ report: ImportEngine.Report, model: BrowserModel) {
            let added = report.results.flatMap(\.imported).filter { $0.0 != .history && $0.0 != .settings }.reduce(0) { $0 + $1.1 }
            check(added == 0, "second import adds nothing (bookmarks, passwords, cookies, reading list, spaces: \(added))")
            check(report.passwordsAdded == 0 && report.passwordsAlreadySaved == 8 && report.passwordConflicts == 0,
                  "second import: 8 passwords already saved")
            check(report.cookiesAdded == 0 && report.cookiesAlreadyInKite == 11,
                  "second import: all 11 candidate cookies already in Kite (\(report.cookiesAlreadyInKite))")
            check(historyRows().count == 6 && historyRows()["https://example.com/"] == 5, "second import: history unchanged")
            check(BookmarkStore.shared.all().count == 18, "second import: still 18 bookmarks")
            check(model.favorites.count == 1 && model.spaces.count == 3, "second import: Arc spaces not duplicated")
        }

        func settingsChoice(_ sources: [BrowserImport.Source], store: WKWebsiteDataStore) async {
            var options = ImportEngine.Options(sources: sources, types: [.settings], dataStore: store)
            options.applySettings = false
            options.defaultBrowserBundleID = "org.mozilla.firefox"
            let report = await importAll(options)
            check(report.settingsSource == "Firefox" && report.settingsPlan?.searchEngine == .bing,
                  "settings come from the default browser (Firefox) when it is imported")
        }

        /// The browser chooser lists fixture browsers without reading any profiles.
        func assistantWindow(summary report: ImportEngine.Report) async {
            ImportAssistant.show()
            var state: [String: Any] = [:]
            let end = Date().addingTimeInterval(15)
            while Date() < end {
                if let controller = Onboarding.current { state = await controller.pageState() }
                if state["ready"] as? Bool == true, !(state["browserKeys"] as? [String] ?? []).isEmpty { break }
                await sleep(0.1)
            }
            let keys = Set(state["browserKeys"] as? [String] ?? [])
            check(Onboarding.current?.mode == .import && keys.isSuperset(of: ["chrome","brave","arc","firefox","zen","safari"])
                  && (state["selected"] as? [String])?.isEmpty == true && Onboarding.current?.session.scans == 0,
                  "Import window lists the fixture browsers and waits for folder approval")
            // `-KiteImportScreenshot <dir>`: PNG of the chooser (this window only).
            if let folder = LaunchArguments.string("KiteImportScreenshot").map({ URL(fileURLWithPath: $0) }) {
                await sleep(0.5)
                _ = await Onboarding.current?.snapshot(to: folder.appendingPathComponent("import-chooser.png"))
            }
            _ = report
            Onboarding.current?.closeNow()
            check(Onboarding.current == nil, "import window closes")
        }
    }
}
#endif
