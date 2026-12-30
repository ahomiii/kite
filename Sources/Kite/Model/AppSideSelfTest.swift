#if DEBUG
import AppKit
import SQLite3
import WebKit

/// Debug-only checks for the session file (compression, identical-write skipping, the older
/// format, downgrades, damaged files, background title ticks) and for the address bar's local
/// rows (pick ranking, bookmarks, private windows) and its connection warm-up, for addresses with a
/// sign-in in them, damaged reading list / permission / history files, and the history's visit log.
///
/// Run invisibly (debug app bundle, own profile):
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO \
///        -KitePasswordStore memory -KiteAppSideSelfTest YES
/// Prints "APPSIDE SELFTEST: n passed, m failed" and quits.
@MainActor
enum AppSideSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteAppSideSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(app)
            await runner.run()
            print(runner.log.joined(separator: "\n"))
            print("APPSIDE SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        var log: [String] = []
        var passed = 0, failed = 0
        init(_ app: AppDelegate) { self.app = app }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; log.append("  ok   \(name)") } else { failed += 1; log.append("  FAIL \(name)") }
        }
        func note(_ text: String) { log.append("  ..   \(text)") }
        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func run() async {
            hiddenWindows()
            sessionFormats()
            sessionContentDigest()
            sessionStore()
            sessionPrefetch()
            iconReadAhead()
            selectedTabLookup()
            sessionCorrupted()
            sessionTiming()
            titleTicks()
            ranking()
            bookmarkIndex()
            bookmarkFile()
            inlineCompletion()
            await addressCredentials()
            damagedLists()
            await historyFile()
            await engineRows()
            await warmUp()
            await quitKeepsScroll()   // last: its page loads end the launch's icon read-ahead (iconReadAhead)
        }

        // MARK: Test windows

        private final class MenuProbe: NSObject, NSMenuDelegate, NSMenuItemValidation {
            var calls: [String] = []
            func menuNeedsUpdate(_ menu: NSMenu) { calls.append("update") }
            func menuWillOpen(_ menu: NSMenu) { calls.append("open") }
            func menuDidClose(_ menu: NSMenu) { calls.append("close") }
            func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { calls.append("validate"); return false }
            @objc func action(_ sender: Any?) { calls.append("action") }
        }

        /// No self-test may put anything on the user's screen (TestWindowGuard). The windows here are
        /// fully transparent: nothing to see even if that were broken.
        func hiddenWindows() {
            guard let display = NSScreen.main?.frame else { note("no display: hidden windows not checked"); return }
            func onDisplay(_ window: NSWindow) -> Bool { NSScreen.screens.contains { $0.frame.intersects(window.frame) } }
            let places = [("in the middle of the display", NSPoint(x: display.midX, y: display.midY)), ("at (-3000, -3000)", NSPoint(x: -3000, y: -3000))]
            for (place, origin) in places {
                let orders: [(String, (NSWindow) -> Void)] = [
                    ("orderFront", { $0.orderFront(nil) }), ("orderBack", { $0.orderBack(nil) }),
                    ("orderFrontRegardless", { $0.orderFrontRegardless() }), ("order(relativeTo:)", { $0.order(.above, relativeTo: 0) }),
                ]
                for (name, order) in orders {
                    let window = NSWindow(contentRect: NSRect(origin: origin, size: NSSize(width: 300, height: 200)), styleMask: [.titled, .closable],
                                          backing: .buffered, defer: true)
                    window.isReleasedWhenClosed = false
                    window.alphaValue = 0
                    order(window)
                    let shown = window.isVisible, size = window.frame.size
                    check(shown && !onDisplay(window) && size.width == 300, "hidden windows: \(name) of a plain window \(place) stays off the display")
                    window.setFrameOrigin(NSPoint(x: display.midX, y: display.midY))
                    let moved = onDisplay(window)
                    window.setFrame(NSRect(x: display.midX, y: display.midY, width: 320, height: 240), display: false)
                    check(!moved && !onDisplay(window), "hidden windows: …nor can it be moved there (\(name))")
                    window.orderOut(nil)
                    check(!window.isVisible, "hidden windows: …and it closes (\(name))")
                }
            }
            let menu = NSMenu(title: "Probe"), probe = MenuProbe()
            menu.delegate = probe
            menu.addItem(withTitle: "Item", action: #selector(MenuProbe.action(_:)), keyEquivalent: "").target = probe
            let chosen = menu.popUp(positioning: nil, at: NSPoint(x: display.midX, y: display.midY), in: nil)
            check(!chosen && probe.calls.first == "update" && probe.calls.contains("validate") && probe.calls.suffix(2) == ["open", "close"],
                  "hidden windows: a menu is filled, validated, opened and closed without being shown (\(probe.calls.joined(separator: " ")))")
            check(menu.items.first?.isEnabled == false, "hidden windows: …and its validation counts")
        }

        // MARK: Sign-in in the address (https://user:password@host/)

        func addressCredentials() async {
            let secret = "kitesecret", wanted = "Basic " + Data("kiteuser:kitesecret".utf8).base64EncodedString()
            guard let server = try? SelfTestHTTPServer(routeWithHeaders: { path, headers in
                var response = SelfTestHTTPServer.Response()
                response.body = Data("<title>Page \(path)</title>signed in".utf8)
                if headers["authorization"] != wanted {
                    response.status = "401 Unauthorized"
                    response.headers["WWW-Authenticate"] = "Basic realm=\"kite\""
                    response.body = Data("<title>No</title>".utf8)
                }
                return response
            }) else { check(false, "sign-in: test server"); return }
            let port = await server.start()
            defer { server.stop() }
            func loaded(_ tab: Tab) async -> String? {
                for _ in 0..<100 {
                    await sleep(0.05)
                    if let view = tab.webView, !view.isLoading, let title = view.title, !title.isEmpty { return title }
                }
                return tab.webView?.title
            }
            let plain = URL(string: "http://127.0.0.1:\(port)/private")!
            let model = BrowserModel(isPrivate: false)
            let tab = model.newTab(url: URL(string: "http://kiteuser:\(secret)@127.0.0.1:\(port)/private")!)
            tab.makeWebView()
            check(await loaded(tab) == "Page /private", "sign-in: the page opens with the password in its address")
            let hits = server.hits("/private")
            tab.reload()
            for _ in 0..<60 where server.hits("/private") == hits { await sleep(0.05) }
            check(await loaded(tab) == "Page /private", "sign-in: …and reloads")

            // History and its suggestions.
            let rows = await withCheckedContinuation { c in HistoryStore.shared.list(query: "/private", limit: 10, offset: 0) { c.resume(returning: $0) } }
            check(rows.map(\.url) == [plain], "sign-in: history keeps the page without it (\(rows.count) rows)")
            let found = await withCheckedContinuation { c in HistoryStore.shared.search(secret, limit: 5) { c.resume(returning: $0) } }
            check(found.isEmpty, "sign-in: typing the password suggests no page")
            HistoryStore.shared.flushSync()
            let onDisk = ["History.sqlite", "History.sqlite-wal"].contains { name in
                (try? Data(contentsOf: support.appendingPathComponent(name)))?.range(of: Data(secret.utf8)) != nil
            }
            check(!onDisk, "sign-in: the password is in no history file")

            // The session file: address and back/forward list.
            clearSessionFiles()
            tab.kind = .pinned
            tab.homeURL = tab.url
            let live = tab.recordSnapshot(refreshAll: true)
            tab.kind = .normal
            check(live.state?.data.range(of: Data(secret.utf8)) != nil, "sign-in: WebKit's back/forward list holds it (what there is to remove)")
            let store = SessionStore()
            store.windowsProvider = { [WindowRecord(favorites: [], spaces: [SpaceRecord(id: UUID(), name: "S", icon: "", theme: .default, pinned: [live], tabs: [], selected: nil)], currentSpace: 0, frame: nil)] }
            store.saveNow(sync: true)
            let saved = SessionStore.read(SessionStore.fileURL)?.windows.first?.allTabs.first
            let bytes = (try? Data(contentsOf: SessionStore.legacyURL)) ?? Data()
            check(!bytes.isEmpty && bytes.range(of: Data(secret.utf8)) == nil && saved?.state?.data.range(of: Data(secret.utf8)) == nil,
                  "sign-in: the saved session doesn't hold it")
            check(saved?.url == plain && saved?.homeURL == plain, "sign-in: …but the page's and the pinned tab's address")
            check(live.url?.user == "kiteuser", "sign-in: …and a tab closed in this run keeps its own")
            if let saved, saved.state != nil {
                let restored = Tab(record: saved)
                restored.makeWebView()
                let title = await loaded(restored)
                check(title == "Page /private" && restored.webView?.url == plain && restored.webView?.backForwardList.currentItem?.url == plain,
                      "sign-in: WebKit takes the cleaned back/forward list (\(title ?? "-"), \(restored.webView?.url?.absoluteString ?? "-"))")
                restored.close()
            } else { check(false, "sign-in: the saved tab keeps its back/forward list") }
            clearSessionFiles()
            let ordinary = Data([0, 0, 0, 2]) + ((try? PropertyListSerialization.data(fromPropertyList: ["u": "https://a.example/@user?x=https://b.example/c@d"], format: .binary, options: 0)) ?? Data())
            check(SavedStateCleaner.clean(ordinary) == ordinary, "sign-in: a list with @ in paths is left as it is")

            // Reading list and bookmarks.
            guard let address = tab.webView?.url else { return }
            check(PredictHash.urlText(address) == PredictHash.urlText(plain), "sign-in: the navigation journal hashes the address without it")
            ReadingList.shared.add(url: address, title: "Private")
            check(ReadingList.shared.items.first?.url == plain && ReadingList.shared.contains(address), "sign-in: the reading list keeps the page without it")
            if let id = ReadingList.shared.items.first?.id { ReadingList.shared.remove(id) }
            BookmarkStore.shared.add(url: address.withoutSignIn, title: "Private")
            check(BookmarkStore.shared.isBookmarked(address) && BookmarkStore.shared.node(for: address)?.url == plain,
                  "sign-in: the page's bookmark is found from its tab")
            BookmarkStore.shared.remove(url: address)
            check(!BookmarkStore.shared.isBookmarked(address), "sign-in: …and removed from it")
            tab.close()
        }

        // MARK: Damaged files

        func damagedLists() {
            func aside(_ name: String) -> [URL] {
                ((try? fm.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)) ?? []).filter { $0.lastPathComponent.hasPrefix(name + " (unreadable") }
            }
            let garbage = Data("not a property list".utf8)
            ReadingList.shared.flushSync()
            let list = support.appendingPathComponent("ReadingList.plist"), sites = support.appendingPathComponent("SitePermissions.plist")
            for (name, file) in [("ReadingList", list), ("SitePermissions", sites)] {
                let before = try? Data(contentsOf: file)
                defer {
                    for url in aside(name) { try? fm.removeItem(at: url) }
                    if let before { try? before.write(to: file) } else { try? fm.removeItem(at: file) }
                }
                func launchAndSave() {
                    if name == "ReadingList" {
                        let store = ReadingList.reloadedForTesting()
                        store.add(url: URL(string: "https://new.example/")!, title: "New")
                        store.flushSync()
                    } else {
                        let store = SitePermissions.reloadedForTesting()
                        store.set(.block, .camera, for: "https://new.example")
                        store.flushForTesting()
                    }
                }
                try? fm.removeItem(at: file)
                launchAndSave()
                check(aside(name).isEmpty && fm.fileExists(atPath: file.path), "damaged: a missing \(name).plist is just an empty list")
                launchAndSave()
                check(aside(name).isEmpty, "damaged: a good \(name).plist stays")
                try? garbage.write(to: file)
                launchAndSave()
                check(aside(name).count == 1 && aside(name).first.flatMap { try? Data(contentsOf: $0) } == garbage,
                      "damaged: an unreadable \(name).plist is kept aside")
                check((try? Data(contentsOf: file)).map { $0 != garbage } == true, "damaged: …and a new one is saved")
            }
        }

        // MARK: History file

        func historyFile() async {
            let folder = support.appendingPathComponent("HistoryTest-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: folder) }
            func sql(_ file: URL, _ text: String) {
                var db: OpaquePointer?
                sqlite3_open(file.path, &db)
                let status = sqlite3_exec(db, text, nil, nil, nil)
                if status != SQLITE_OK { check(false, "history: test SQL (\(String(cString: sqlite3_errmsg(db))))") }
                sqlite3_close(db)
            }
            func number(_ file: URL, _ text: String) -> Int {
                var db: OpaquePointer?, statement: OpaquePointer?
                sqlite3_open(file.path, &db)
                defer { sqlite3_finalize(statement); sqlite3_close(db) }
                guard sqlite3_prepare_v2(db, text, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW else { return -1 }
                return Int(sqlite3_column_int64(statement, 0))
            }
            func rows(_ store: HistoryStore) async -> [String: HistoryStore.Entry] {
                let list = await withCheckedContinuation { c in store.list(query: "", limit: 1000, offset: 0) { c.resume(returning: $0) } }
                return Dictionary(list.map { ($0.url.absoluteString, $0) }, uniquingKeysWith: { a, _ in a })
            }
            func clear(_ store: HistoryStore, hours: Double) async -> Bool {
                await withCheckedContinuation { c in store.delete(since: Date(timeIntervalSinceNow: -hours * 3600)) { c.resume(returning: $0) } }
            }
            func visit(_ store: HistoryStore, _ url: String, _ times: Int = 1) { for _ in 0..<times { store.recordVisit(url: URL(string: url)!, title: "T") } }
            func age(_ entry: HistoryStore.Entry?) -> Double { entry.map { -$0.lastVisit.timeIntervalSinceNow / 3600 } ?? -1 }
            func asides() -> [String] { ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.contains("(unreadable") }.sorted() }
            let old = """
                CREATE TABLE visits(url TEXT PRIMARY KEY, host TEXT, title TEXT, count INTEGER NOT NULL DEFAULT 1, last REAL NOT NULL);
                CREATE INDEX visits_last ON visits(last); CREATE INDEX visits_host ON visits(host);
                """
            let now = Date().timeIntervalSince1970
            func row(_ url: String, _ count: Int, hoursAgo: Double) -> String {
                "INSERT INTO visits VALUES('\(url)', 'h', 'T', \(count), \(String(format: "%.6f", now - hoursAgo * 3600)));"
            }

            // A database of an earlier Kite: opened in place, sign-ins removed, then partly cleared.
            let file = folder.appendingPathComponent("History.sqlite")
            sql(file, old + row("https://legacy.example/", 5, hoursAgo: 72) + row("https://recent.example/", 4, hoursAgo: 0.5)
                + row("https://u:oldsecret@site.example/a", 2, hoursAgo: 5) + row("https://site.example/a", 3, hoursAgo: 9)
                + row("https://oldsecret@alone.example/", 1, hoursAgo: 7) + row("https://medium.example/@user", 1, hoursAgo: 30))
            var store = HistoryStore(file: file)
            _ = await rows(store)   // opens it; the clean-up is queued behind
            store.flushSync()
            var all = await rows(store)
            check(all.count == 5 && all["https://legacy.example/"]?.visits == 5 && all["https://medium.example/@user"] != nil, "history: an existing database opens as it was (\(all.keys.sorted()))")
            check(all["https://site.example/a"]?.visits == 5 && abs(age(all["https://site.example/a"]) - 5) < 0.1 && all["https://alone.example/"]?.visits == 1,
                  "history: stored sign-ins are removed, and the page's two rows become one")
            let leaked = ["", "-wal"].contains { (try? Data(contentsOf: URL(fileURLWithPath: file.path + $0)))?.range(of: Data("oldsecret".utf8)) != nil }
            check(!leaked && number(file, "PRAGMA user_version") == 2, "history: …from the files too, once")

            visit(store, "https://legacy.example/", 2)
            visit(store, "https://twice.example/")
            store.flushSync()
            // That first visit was two days ago.
            sql(file, "UPDATE visits SET last = last - 172800 WHERE url LIKE '%twice%'; UPDATE visit_log SET time = time - 172800000000 WHERE page = (SELECT rowid FROM visits WHERE url LIKE '%twice%');")
            visit(store, "https://twice.example/", 3)
            visit(store, "https://new.example/", 2)
            all = await rows(store)
            check(all["https://twice.example/"]?.visits == 4 && all["https://legacy.example/"]?.visits == 7 && age(all["https://legacy.example/"]) < 0.1, "history: visits are counted")
            check(await clear(store, hours: 1), "history: clearing the last hour succeeds")
            all = await rows(store)
            check(all["https://new.example/"] == nil, "history: the last hour cleared takes a page first visited in it")
            check(all["https://recent.example/"] == nil, "history: …and one whose earlier visits have no known time")
            check(all["https://twice.example/"]?.visits == 1 && abs(age(all["https://twice.example/"]) - 48) < 0.1,
                  "history: a page visited before stays, with that visit (\(all["https://twice.example/"]?.visits ?? 0), \(age(all["https://twice.example/"])) h)")
            check(all["https://legacy.example/"]?.visits == 5 && abs(age(all["https://legacy.example/"]) - 72) < 0.1,
                  "history: …also when it was recorded by an earlier Kite (\(all["https://legacy.example/"]?.visits ?? 0))")
            check(number(file, "SELECT count(*) FROM visit_log") == 1, "history: no cleared visit is left in the log")
            visit(store, "https://legacy.example/")
            store.flushSync()
            sql(file, "DELETE FROM visit_log WHERE page = (SELECT rowid FROM visits WHERE url LIKE '%legacy%');")   // a crash: not written yet
            check(await clear(store, hours: 24), "history: clearing 24 hours succeeds")
            all = await rows(store)
            check(all["https://twice.example/"]?.visits == 1 && all["https://site.example/a"] == nil, "history: ranges add up after one another (\(all.mapValues(\.visits)))")
            check(abs(age(all["https://legacy.example/"]) - 72) < 0.1, "history: a visit missing from the log leaves no trace of its time")
            check(await clear(store, hours: 100), "history: clearing 100 hours succeeds")
            all = await rows(store)
            check(all.isEmpty && number(file, "SELECT count(*) FROM visit_log") == 0, "history: a range that covers everything leaves nothing")

            // The import writes with its own connection.
            visit(store, "https://both.example/", 2)
            store.flushSync()
            let written = HistoryWriter(file: file).write([
                .init(url: "https://both.example/#x", title: "B", count: 9, last: now - 50 * 3600),
                .init(url: "https://u:p@imported.example/", title: "I", count: 3, last: now - 60 * 3600)])
            visit(store, "https://imported.example/")
            all = await rows(store)
            check(written == 2 && all["https://both.example/"]?.visits == 9 && all["https://imported.example/"]?.visits == 4, "history: the import merges with both tables")
            _ = await clear(store, hours: 1)
            all = await rows(store)
            check(all["https://both.example/"]?.visits == 7 && abs(age(all["https://both.example/"]) - 50) < 0.1 && all["https://imported.example/"]?.visits == 3,
                  "history: …and a cleared hour leaves what was imported (\(all.mapValues(\.visits)))")

            // The log stays small: visits older than any range become part of the page's row.
            visit(store, "https://long.example/", 3)
            store.flushSync()
            sql(file, "UPDATE visits SET last = last - 40 * 86400 WHERE url LIKE '%long%'; UPDATE visit_log SET time = time - 40 * 86400000000;")
            store = HistoryStore(file: file)
            visit(store, "https://long.example/")
            store.flushSync()
            check(number(file, "SELECT count(*) FROM visit_log") == 1, "history: visits older than five weeks leave the log")
            _ = await clear(store, hours: 1)
            all = await rows(store)
            check(all["https://long.example/"]?.visits == 3 && abs(age(all["https://long.example/"]) - 960) < 0.1, "history: …and still count")
            _ = await withCheckedContinuation { c in store.delete(urls: ["https://long.example/", "https://both.example/"]) { c.resume(returning: $0) } }
            check(number(file, "SELECT count(*) FROM visit_log") == 0, "history: a deleted page's visits leave the log")

            // Problems that pass: the file stays, and history goes on.
            visit(store, "https://kept.example/")
            store.flushSync()
            var lock: OpaquePointer?
            sqlite3_open(file.path, &lock)
            sqlite3_exec(lock, "BEGIN IMMEDIATE", nil, nil, nil)
            visit(store, "https://busy.example/")
            store.flushSync()
            sqlite3_exec(lock, "ROLLBACK", nil, nil, nil)
            sqlite3_close(lock)
            visit(store, "https://after.example/")
            all = await rows(store)
            check(asides().isEmpty && all["https://kept.example/"] != nil && all["https://after.example/"] != nil, "history: a locked database is not a damaged one")
            store = HistoryStore(file: folder.appendingPathComponent("None.sqlite"))   // closes the other
            chmod(file.path, 0)
            store = HistoryStore(file: file)
            visit(store, "https://denied.example/")
            store.flushSync()
            check(asides().isEmpty, "history: nor one Kite may not read")
            chmod(file.path, 0o600)
            visit(store, "https://again.example/")
            all = await rows(store)
            check(all["https://kept.example/"] != nil && all["https://again.example/"] != nil, "history: …and it works again once that has passed")

            // Damaged: found while in use (some pages of the file), and at the start (no database at all).
            sql(file, "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 4000) INSERT INTO visits(url, host, title, count, last) SELECT 'https://many.example/' || i, 'many.example', 'Many', 1, 1000 + i FROM n;")
            store = HistoryStore(file: folder.appendingPathComponent("None.sqlite"))
            if let handle = try? FileHandle(forWritingTo: file) {
                let size = (try? handle.seekToEnd()) ?? 0
                try? handle.seek(toOffset: 8192)
                try? handle.write(contentsOf: Data(repeating: 0xA5, count: Int(size) - 8192))
                try? handle.close()
            }
            store = HistoryStore(file: file)
            visit(store, "https://first.example/")
            all = await rows(store)
            check(asides().contains { $0.hasSuffix(".sqlite") } && Array(all.keys) == ["https://first.example/"], "history: a file damaged inside is moved aside, the visit is recorded in a new one (\(all.count))")
            _ = await withCheckedContinuation { c in store.clear { c.resume(returning: $0) } }
            check(asides().isEmpty, "history: clearing all history takes the damaged file along")
            store = HistoryStore(file: folder.appendingPathComponent("None.sqlite"))
            for suffix in ["", "-wal", "-shm"] { try? Data(repeating: 0x6B, count: 9000).write(to: URL(fileURLWithPath: file.path + suffix)) }
            store = HistoryStore(file: file)
            visit(store, "https://first.example/")
            all = await rows(store)
            check(Array(all.keys) == ["https://first.example/"], "history: a file that is no database is replaced (\(all.count))")
            let kept = asides()
            check(kept.contains { $0.hasSuffix(".sqlite") && (try? Data(contentsOf: folder.appendingPathComponent($0))) == Data(repeating: 0x6B, count: 9000) },
                  "history: …and kept aside (\(kept))")

            // Cost of a visit.
            let urls = (0..<500).map { URL(string: "https://cost.example/\($0)")! }
            let start = CACurrentMediaTime()
            for round in 0..<6 { for url in urls { store.recordVisit(url: url, title: "Round \(round)") } }
            store.flushSync()
            check(number(file, "SELECT count(*) FROM visit_log") == 3001, "history: every visit reaches the log (\(number(file, "SELECT count(*) FROM visit_log")))")
            note(String(format: "history: %.1f µs per recorded visit (3,000 visits, 500 pages)", (CACurrentMediaTime() - start) / 3000 * 1e6))
        }

        // MARK: Session

        let fm = FileManager.default
        var support: URL { AppPaths.support }

        /// A session of `tabs` tabs, each with a back/forward state of `stateBytes` bytes that
        /// repeats like WebKit's (near-identical entries).
        func record(tabs: Int, stateBytes: Int = 2_000, title: String = "Tab") -> SessionRecord {
            let entry = Array("SessionHistoryEntryData url https://example.com/page?id=".utf8)
            let records = (0..<tabs).map { index -> TabRecord in
                var state = Data()
                state.reserveCapacity(stateBytes)
                var n = 0
                while state.count < stateBytes {
                    state.append(contentsOf: entry)
                    state.append(contentsOf: Array("\(index)-\(n)|".utf8))
                    n += 1
                }
                return TabRecord(id: UUID(), kind: .normal, url: URL(string: "https://site\(index).example/page"), homeURL: nil,
                                 title: "\(title) \(index)", state: TabState(state), lastActive: Date(timeIntervalSinceReferenceDate: 800_000_000))
            }
            let space = SpaceRecord(id: UUID(), name: "Space", icon: "", theme: .default, pinned: [], tabs: records,
                                    selected: records.first?.id)
            return SessionRecord(windows: [WindowRecord(favorites: [], spaces: [space], currentSpace: 0, frame: nil)])
        }

        func plist(_ record: SessionRecord) -> Data {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            return (try? encoder.encode(record)) ?? Data()
        }

        /// The session saved at quit has each live tab's back/forward list as WebKit has it then (the
        /// page's scroll position included), not as it was cached at the page's last load.
        func quitKeepsScroll() async {
            guard let server = try? SelfTestHTTPServer(route: { _ in
                var response = SelfTestHTTPServer.Response()
                response.body = Data("<title>Tall</title><body style='margin:0'><div style='height:30000px'>tall</div></body>".utf8)
                return response
            }) else { check(false, "quit: test server"); return }
            let port = await server.start()
            defer { server.stop() }
            let url = URL(string: "http://127.0.0.1:\(port)/tall")!
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            func scrollY(_ view: WKWebView?) async -> Int {
                guard let view else { return -1 }
                return (try? await view.evaluateJavaScript("Math.round(window.scrollY)")) as? Int ?? -1
            }
            let tab = model.newTab(url: url, select: true)
            controller.showSelectedTab()
            for _ in 0..<80 { await sleep(0.1); if tab.webView?.isLoading == false, tab.committedURL != nil { break } }
            await sleep(0.3)
            _ = tab.record   // a periodic save after the load
            _ = try? await tab.webView?.evaluateJavaScript("window.scrollTo(0, 5000); 1")
            await sleep(1)
            /// The page as a restored session brings it back: selected in the window, its list given to WebKit.
            func scrollAfterRestore(_ state: TabState?) async -> Int {
                guard let state else { return -1 }
                let restored = Tab(url: url, isPrivate: false)
                restored.interactionState = state
                model.insert(restored, select: true)
                controller.showSelectedTab()
                var y = 0
                for _ in 0..<40 {
                    await sleep(0.1)
                    if restored.webView?.isLoading == false { y = await scrollY(restored.webView); if y > 0 { break } }
                }
                model.close(restored)
                return y
            }
            let live = await scrollAfterRestore(TabState(tab.webView?.interactionState))
            note("WebKit's own back/forward list brings the page back at y=\(live)")
            let store = SessionStore()
            store.windowsProvider = { [model.record] }
            clearSessionFiles()
            store.saveNow(sync: true)
            let saved = SessionStore.read(SessionStore.fileURL)?.windows.first?.allTabs.first { $0.id == tab.id }
            let quit = await scrollAfterRestore(saved?.state)
            check(live < 1000 || quit > 1000, "quit: the saved session keeps a scrolled page's position (live list y=\(live), saved y=\(quit))")
            clearSessionFiles()
            controller.window?.close()
            await sleep(0.2)
        }

        func ids(_ record: SessionRecord?) -> [UUID] { record?.windows.flatMap { $0.allTabs.map(\.id) } ?? [] }
        func titles(_ record: SessionRecord?) -> [String] { record?.windows.flatMap { $0.allTabs.map(\.title) } ?? [] }

        func clearSessionFiles() {
            let names = (try? fm.contentsOfDirectory(atPath: support.path)) ?? []
            for name in names where name.hasPrefix("Session") || name.hasPrefix("Last Session") || name.hasPrefix(".Last Session") {
                try? fm.removeItem(at: support.appendingPathComponent(name))
            }
        }

        func modified(_ url: URL) -> Date? { (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }

        func sessionFormats() {
            let original = record(tabs: 5, stateBytes: 20_000)
            let raw = plist(original)
            guard let packed = SessionFile.compressed(raw) else { check(false, "session: compresses"); return }
            check(packed.starts(with: SessionFile.magic), "session: the compressed form starts with KSZ1")
            check(packed.count * 4 < raw.count, "session: LZFSE shrinks a session \(raw.count) → \(packed.count) bytes")
            let decoded = SessionFile.decode(packed)
            check(ids(decoded) == ids(original) && titles(decoded) == titles(original)
                  && decoded?.windows.first?.allTabs.map(\.state) == original.windows.first?.allTabs.map(\.state),
                  "session: new format round trip keeps every tab, title and back/forward state")
            let old = SessionFile.decode(raw)
            check(ids(old) == ids(original) && old?.windows.first?.allTabs.map(\.state) == original.windows.first?.allTabs.map(\.state),
                  "session: old format (bare binary plist) still decodes")
            // A few seconds old, the states are kept compressed; the file stays the same.
            let states = original.windows.flatMap { $0.allTabs.compactMap(\.state) }, plain = states.map(\.data)
            TabState.packNowForTesting()
            let stored = states.reduce(0) { $0 + $1.storedBytes }
            check(stored * 4 < plain.reduce(0) { $0 + $1.count } && states.map(\.data) == plain,
                  "session: back/forward states are compressed in memory (\(plain.reduce(0) { $0 + $1.count }) → \(stored) bytes) and read back the same")
            check(plist(original) == raw, "session: encoding the same session twice gives the same bytes (identical writes can be skipped)")
            check(SessionFile.decode(Data(packed.prefix(packed.count / 2))) == nil, "session: a truncated compressed file is rejected")
            var badLength = packed
            badLength[4] ^= 0x01
            check(SessionFile.decode(badLength) == nil, "session: a compressed file whose length doesn't match is rejected")
            check(SessionFile.decode(SessionFile.magic + Data(repeating: 0x5A, count: 64)) == nil, "session: KSZ1 followed by garbage is rejected")
            check(SessionFile.decode(Data("not a session".utf8)) == nil, "session: garbage is rejected")
            check(SessionFile.decode(Data()) == nil, "session: an empty file is rejected")
        }

        /// The restored tabs' icons read ahead of the first window (FaviconStore.readAhead). Closes
        /// the launch's store at the end, as `LaunchWarmup.finish` does.
        func iconReadAhead() {
            let folder = FaviconStore.shared.folderForTesting
            func url(_ name: String) -> URL { URL(string: "https://\(name).readahead.example/page")! }
            func file(_ name: String) -> URL { folder.appendingPathComponent("\(name).readahead.example.rgba") }
            let icon = Data((0..<FaviconStore.rawByteCount).map { [200, 90, 30, 255][$0 % 4] }), blank = Data(count: FaviconStore.rawByteCount)
            for name in ["a", "b", "c"] { try? icon.write(to: file(name)) }
            try? blank.write(to: file("blank"))
            try? Data([1, 2, 3]).write(to: file("damaged"))
            let missing = url("none")
            FaviconStore.readAhead([url("a"), url("a"), url("b"), url("blank"), url("damaged"), missing, URL(string: "kite://settings")!])
            for name in ["a", "b", "c"] { try? fm.removeItem(at: file(name)) }   // only what was read ahead is left
            let shown = FaviconStore.shared.cachedIcon(for: url("a"))
            check(shown?.size == NSSize(width: 16, height: 16) && shown?.tiffRepresentation == FaviconStore.image(rawPixels: icon)?.tiffRepresentation,
                  "icons: a restored tab's icon comes from the read-ahead, unchanged")
            check(FaviconStore.shared.cachedIcon(for: url("a")) === shown, "icons: …and stays cached")
            check(FaviconStore.shared.cachedIcon(for: url("blank")) == nil && !fm.fileExists(atPath: file("blank").path),
                  "icons: a blank icon is not read ahead (and is removed, as before)")
            check(FaviconStore.shared.cachedIcon(for: url("damaged")) == nil && FaviconStore.shared.cachedIcon(for: missing) == nil,
                  "icons: nor a damaged or missing one")
            // Stored after the read-ahead listed the folder (an import right after launch), as storeImported stores it.
            let late = url("late")
            check(FaviconStore.shared.cachedIcon(for: late) == nil, "icons: no icon yet for a host the read-ahead found no file for")
            try? icon.write(to: file("late"))
            FaviconStore.shared.iconsImported()
            check(FaviconStore.shared.cachedIcon(for: late) != nil, "icons: …an icon imported for it meanwhile is shown")
            try? fm.removeItem(at: file("late"))
            FaviconStore.endReadAhead()
            check(FaviconStore.shared.cachedIcon(for: url("b")) == nil, "icons: what no tab asked for is dropped after launch")
            try? icon.write(to: file("c"))
            FaviconStore.readAhead([url("c")])
            try? fm.removeItem(at: file("c"))
            check(FaviconStore.shared.cachedIcon(for: url("c")) == nil, "icons: …and nothing is read ahead later")
            try? fm.removeItem(at: file("damaged"))
        }

        func sessionStore() {
            clearSessionFiles()
            let a = record(tabs: 4, stateBytes: 8_000, title: "A")
            // 1. The update: only the old Session.plist exists.
            try? plist(a).write(to: SessionStore.legacyURL, options: .atomic)
            let first = SessionStore()
            check(SessionStore.sources() == [SessionStore.legacyURL], "store: an old Session.plist alone is the source")
            first.preserveLastSession()
            check(fm.fileExists(atPath: SessionStore.legacyLastSessionURL.path) && !fm.fileExists(atPath: SessionStore.lastSessionURL.path),
                  "store: Last Session is kept in the form read (Last Session.plist)")
            check(ids(first.load()) == ids(a), "store: the old session loads after the update")
            check(ids(first.loadLastSession()) == ids(a), "store: …and is offered as the last session")
            check(first.lastSessionTabIDs().flatMap { $0 } == ids(a), "store: last session tab ids from Last Session.plist")

            // 2. Periodic saves write the compressed file, once per content.
            first.windowsProvider = { a.windows }
            first.saveNow(sync: false)
            var writes = first.writesForTesting
            check(writes.written == 1 && fm.fileExists(atPath: SessionStore.fileURL.path), "store: a save writes Session.kses")
            let kses = (try? Data(contentsOf: SessionStore.fileURL)) ?? Data()
            check(kses.starts(with: SessionFile.magic), "store: Session.kses is compressed")
            check(ids(SessionStore.read(SessionStore.fileURL)) == ids(a), "store: Session.kses reads back")
            check(ids(SessionStore.read(SessionStore.legacyURL)) == ids(a), "store: a periodic save leaves the old Session.plist's content as it was")
            check(SessionFile.hasMirrorMark(SessionStore.legacyURL), "store: …marked as superseded by Session.kses")
            check(SessionStore.sources().first == SessionStore.fileURL, "store: Session.kses (newer) is now the source")
            let stamp = modified(SessionStore.fileURL)
            first.saveNow(sync: false)
            writes = first.writesForTesting
            check(writes.written == 1 && writes.skipped == 1 && modified(SessionStore.fileURL) == stamp,
                  "store: saving identical content writes nothing")
            var decaying = a
            for visits in [3.0, 2.9999, 2.9998] {
                decaying.windows[0].spaces[0].tabs[0].visits = visits
                first.windowsProvider = { decaying.windows }
                first.saveNow(sync: false)
            }
            check(first.writesForTesting.written == 1 && modified(SessionStore.fileURL) == stamp,
                  "store: …nor does a tab's decaying visit count alone")
            var b = a
            b.windows[0].spaces[0].tabs[0].visits = 2.5
            b.windows[0].spaces[0].tabs[0].title = "Changed"
            first.windowsProvider = { b.windows }
            first.saveNow(sync: false)
            check(first.writesForTesting.written == 2 && titles(SessionStore.read(SessionStore.fileURL)).first == "Changed",
                  "store: changed content is written")
            check(SessionStore.read(SessionStore.fileURL)?.windows[0].spaces[0].tabs[0].visits == 2.5, "store: …with the visit counts")

            // 3. Quit: the uncompressed mirror for an older Kite.
            first.saveNow(sync: true)
            check(SessionFile.hasMirrorMark(SessionStore.legacyURL), "store: quitting writes the marked Session.plist mirror")
            let mirror = try? PropertyListDecoder().decode(SessionRecord.self, from: (try? Data(contentsOf: SessionStore.legacyURL)) ?? Data())
            check(titles(mirror).first == "Changed", "store: the mirror is a bare binary plist an older Kite reads (current content)")
            check(SessionStore.sources().first == SessionStore.fileURL, "store: with a marked mirror, Session.kses stays the source")
            let mirrorStamp = modified(SessionStore.legacyURL)
            first.saveNow(sync: true)
            check(modified(SessionStore.legacyURL) == mirrorStamp, "store: an unchanged mirror isn't rewritten")

            // 4. Downgrade: an older Kite writes Session.plist (atomically, unmarked), later.
            var c = b
            c.windows[0].spaces[0].tabs[0].title = "Older build"
            try? plist(c).write(to: SessionStore.legacyURL, options: .atomic)
            try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: SessionStore.legacyURL.path)
            check(!SessionFile.hasMirrorMark(SessionStore.legacyURL), "store: an older build's write drops the mark")
            let second = SessionStore()
            check(SessionStore.sources().first == SessionStore.legacyURL, "store: after a downgrade, the older build's newer Session.plist is the source")
            second.preserveLastSession()
            check(titles(second.load()).first == "Older build", "store: …and its session is what loads")
            check(fm.fileExists(atPath: SessionStore.legacyLastSessionURL.path) && !fm.fileExists(atPath: SessionStore.lastSessionURL.path),
                  "store: one Last Session file, in the form read")

            // 5. The next launch reads the compressed file and keeps Last Session compressed.
            second.windowsProvider = { c.windows }
            second.saveNow(sync: false)
            _ = second.writesForTesting   // waits for the write
            check(SessionFile.hasMirrorMark(SessionStore.legacyURL), "store: the first compressed write marks the older Session.plist as superseded")
            let third = SessionStore()
            third.preserveLastSession()
            check(SessionStore.sources().first == SessionStore.fileURL && titles(third.load()).first == "Older build",
                  "store: Session.kses written since is the source again")
            check(fm.fileExists(atPath: SessionStore.lastSessionURL.path) && !fm.fileExists(atPath: SessionStore.legacyLastSessionURL.path),
                  "store: Last Session.kses replaces Last Session.plist")
            check(third.lastSessionTabIDs().flatMap { $0 } == ids(c), "store: the launch's last-session ids come without another decode")
            check(ids(third.loadLastSession()) == ids(c),
                  "store: the compressed last session reads back")
            check(third.load() != nil, "store: load() after the launch's handed-over copy reads the file again")
        }

        func selectedTabLookup() {
            let model = BrowserModel(isPrivate: false)
            let space = model.currentSpace
            let a = Tab(url: nil), b = Tab(url: nil)
            space.tabs = [a, b]
            space.selectedTabID = b.id
            check(model.selectedTab === b, "selection: tab found")
            space.tabs.swapAt(0, 1)
            check(model.selectedTab === b, "selection: reorder invalidates the index")
            space.tabs.removeFirst()
            check(model.selectedTab == nil, "selection: removed tab is gone")
            space.pinned.append(b)
            check(model.selectedTab === b, "selection: the same ID can reappear pinned")
            let replacement = Tab(id: b.id, url: nil)
            space.tabs.append(replacement)
            check(model.selectedTab === replacement, "selection: an ordinary tab still wins a duplicate ID")
            space.selectedTabID = a.id
            check(model.selectedTab === a, "selection: switching tabs invalidates the index")
        }

        /// `main` reads the session ahead of the launch; what it read counts only while the files are unchanged.
        func sessionPrefetch() {
            func save(_ record: SessionRecord, sync: Bool) {
                let store = SessionStore()
                store.windowsProvider = { record.windows }
                store.saveNow(sync: sync)
                _ = store.writesForTesting   // waits for the write
            }
            /// A launch: the read ahead, `meanwhile`, then what `AppDelegate` does.
            func launch(meanwhile: () -> Void = {}) -> SessionStore {
                SessionStore.prefetch()
                usleep(50_000)
                meanwhile()
                let store = SessionStore()
                store.preserveLastSession()
                return store
            }
            clearSessionFiles()
            check(launch().load() == nil, "prefetch: no session file, no session")
            let a = record(tabs: 4, stateBytes: 8_000, title: "A"), b = record(tabs: 3, title: "B"), c = record(tabs: 2, title: "C")
            save(a, sync: true)
            let same = launch()
            check(same.lastSessionTabIDs().flatMap { $0 } == ids(a), "prefetch: the last session's ids are known")
            let loaded = same.load()
            check(ids(loaded) == ids(a) && loaded?.windows.first?.allTabs.map(\.state) == a.windows.first?.allTabs.map(\.state),
                  "prefetch: the session read ahead is what loads, page states included")
            check(ids(same.loadLastSession()) == ids(a), "prefetch: …and is kept as Last Session")
            check(ids(launch(meanwhile: { save(b, sync: false) }).load()) == ids(b),
                  "prefetch: a session another Kite saved meanwhile (it was quitting) is read again")
            let older = launch(meanwhile: {
                try? plist(c).write(to: SessionStore.legacyURL, options: .atomic)
                try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: SessionStore.legacyURL.path)
            })
            check(ids(older.load()) == ids(c) && ids(older.loadLastSession()) == ids(c), "prefetch: …also when an older Kite saved Session.plist")
            clearSessionFiles()
            save(a, sync: false)
            let gone = launch(meanwhile: { try? fm.removeItem(at: SessionStore.fileURL) })
            check(gone.load() == nil, "prefetch: a session file removed meanwhile isn't restored")
            save(a, sync: true)
            try? (SessionFile.magic + Data(repeating: 7, count: 300)).write(to: SessionStore.fileURL)
            check(ids(launch().load()) == ids(a) && !fm.fileExists(atPath: SessionStore.fileURL.path),
                  "prefetch: a damaged Session.kses is moved aside and the mirror loads")
            let left = (try? fm.contentsOfDirectory(atPath: support.path)) ?? []
            check(!left.contains { $0.hasPrefix(".Last Session") }, "prefetch: no staged copy is left behind")
            clearSessionFiles()
        }

        func sessionCorrupted() {
            clearSessionFiles()
            let a = record(tabs: 3, title: "Good")
            let store = SessionStore()
            store.windowsProvider = { a.windows }
            store.saveNow(sync: true)   // Session.kses + marked mirror
            var damaged = (try? Data(contentsOf: SessionStore.fileURL)) ?? Data()
            damaged.removeLast(damaged.count / 3)
            try? damaged.write(to: SessionStore.fileURL)
            let next = SessionStore()
            next.preserveLastSession()
            let names = (try? fm.contentsOfDirectory(atPath: support.path)) ?? []
            check(names.contains { $0.hasPrefix("Session (unreadable") && $0.hasSuffix(".kses") },
                  "corrupt: a damaged Session.kses is moved aside, not overwritten")
            check(titles(next.load()) == titles(a), "corrupt: the mirror Session.plist restores the session instead")

            // Damaged with no mirror: nothing restores, the previous Last Session stays offered.
            clearSessionFiles()
            let older = SessionStore()
            older.windowsProvider = { a.windows }
            older.saveNow(sync: false)
            _ = older.writesForTesting
            older.preserveLastSession()   // copies to Last Session.kses (as a launch would have)
            let b = record(tabs: 2, title: "Lost")
            older.windowsProvider = { b.windows }
            older.saveNow(sync: false)
            _ = older.writesForTesting
            try? (SessionFile.magic + Data(repeating: 7, count: 300)).write(to: SessionStore.fileURL)
            let last = SessionStore()
            last.preserveLastSession()
            check(last.load() == nil, "corrupt: a damaged file alone restores nothing (and isn't decoded as empty)")
            check(!fm.fileExists(atPath: SessionStore.fileURL.path), "corrupt: …and is moved aside")
            check(titles(last.loadLastSession()) == titles(a), "corrupt: the previous run's Last Session stays offered")
            clearSessionFiles()
        }

        /// Decoding the session at launch: a session like the owner's (26 tabs, ~2 MB) from the
        /// plist and from the compressed file. Debug build: the absolute numbers are higher
        /// than in release; the comparison is what matters.
        func sessionTiming() {
            let big = record(tabs: 26, stateBytes: 76_000)
            let raw = plist(big)
            guard let packed = SessionFile.compressed(raw) else { check(false, "timing: compresses"); return }
            clearSessionFiles()
            try? raw.write(to: SessionStore.legacyURL)
            try? packed.write(to: SessionStore.fileURL)
            func median(_ url: URL) -> Double {
                var times: [Double] = []
                for _ in 0..<7 {
                    let start = CACurrentMediaTime()
                    _ = SessionStore.read(url)
                    times.append((CACurrentMediaTime() - start) * 1000)
                }
                return times.sorted()[3]
            }
            _ = median(SessionStore.fileURL)
            let plain = median(SessionStore.legacyURL), compressed = median(SessionStore.fileURL)
            let start = CACurrentMediaTime()
            _ = SessionFile.compressed(raw)
            let encode = (CACurrentMediaTime() - start) * 1000
            note(String(format: "timing: %d B plist → %d B compressed; read+decode %.1f ms (plist) vs %.1f ms (compressed); compress %.1f ms",
                        raw.count, packed.count, plain, compressed, encode))
            check(compressed <= plain * 1.25 + 2, "timing: reading the compressed session costs no more than the plist (\(String(format: "%.1f vs %.1f ms", compressed, plain)))")
            clearSessionFiles()
        }

        func titleTicks() {
            let first = TabRecord(id: UUID(), kind: .normal, url: URL(string: "https://a.example/"), homeURL: nil, title: "A", state: nil, lastActive: nil)
            let second = TabRecord(id: UUID(), kind: .normal, url: URL(string: "https://b.example/"), homeURL: nil, title: "B", state: nil, lastActive: nil)
            let space = SpaceRecord(id: UUID(), name: "S", icon: "", theme: .default, pinned: [], tabs: [first, second], selected: first.id)
            let model = BrowserModel(record: WindowRecord(favorites: [], spaces: [space], currentSpace: 0, frame: nil))
            guard let selected = model.selectedTab, let background = model.allTabs.first(where: { $0 !== selected }) else {
                check(false, "ticks: model with two tabs"); return
            }
            let store = SessionStore.shared
            var before = store.saveRequests
            model.tabDidChange(background, .title)
            check(store.saveRequests == before, "ticks: a background tab's title change schedules no session save")
            before = store.saveRequests
            model.tabDidChange(selected, .title)
            check(store.saveRequests == before + 1, "ticks: the selected tab's title change still saves")
            before = store.saveRequests
            model.tabDidChange(background, .url)
            check(store.saveRequests == before + 1, "ticks: a background tab's URL change still saves")
            before = store.saveRequests
            let privateModel = BrowserModel(isPrivate: true)
            privateModel.structureDidChange()
            check(store.saveRequests == before, "ticks: private windows never save")
        }

        /// Walks every stored property of the session record structs via Mirror so a newly added
        /// field cannot be silently omitted from `SessionRecord.contentDigest(includeVisits:)`.
        func sessionContentDigest() {
            let folderID = UUID(), groupID = UUID(), tabID = UUID(), pinID = UUID(), favID = UUID(), spaceID = UUID()
            let stateA = TabState(Data(repeating: 0x41, count: 4096))
            let stateB = TabState(Data(repeating: 0x42, count: 4096))
            let baseTab = TabRecord(
                id: tabID, kind: .normal,
                url: URL(string: "https://a.example/page"),
                homeURL: URL(string: "https://a.example/home"),
                title: "Title A", state: stateA,
                lastActive: Date(timeIntervalSinceReferenceDate: 1_000),
                folderID: folderID, groupID: groupID, visits: 3.5,
                bgeSmallV1: Data([1, 2, 3, 4]), searchDescription: "Desc A"
            )
            let pinnedTab = TabRecord(id: pinID, kind: .pinned, url: URL(string: "https://p.example/"), homeURL: nil, title: "Pin", state: nil, lastActive: nil)
            let favTab = TabRecord(id: favID, kind: .favorite, url: URL(string: "https://f.example/"), homeURL: nil, title: "Fav", state: nil, lastActive: nil)
            let folder = FolderRecord(id: folderID, name: "Folder A", collapsed: false, position: 0)
            let group = TabGroupRecord(id: groupID, title: "Group A", color: .blue, collapsed: false)
            let theme = SpaceTheme(primary: "#112233", secondary: "#445566")
            let space = SpaceRecord(id: spaceID, name: "Space A", icon: "star", theme: theme, pinned: [pinnedTab], tabs: [baseTab], selected: tabID, folders: [folder])
            let pane = SplitNodeRecord(tab: tabID, axis: nil, size: 0.5, children: nil)
            let splitRoot = SplitNodeRecord(tab: nil, axis: "row", size: 1, children: [pane, SplitNodeRecord(tab: pinID, axis: nil, size: 0.5, children: nil)])
            let split = SplitRecord(layout: "columns", root: splitRoot)
            let window = WindowRecord(favorites: [favTab], spaces: [space], currentSpace: 0, frame: "{{0, 0}, {1200, 800}}", groups: [group], splits: [split])
            let base = SessionRecord(version: 1, windows: [window])

            let baseNoVisits = base.contentDigest(includeVisits: false)
            let baseWithVisits = base.contentDigest(includeVisits: true)

            func verifyStruct(_ typeName: String, value: Any, mutators: [String: (inout SessionRecord) -> Void], visitsOnly: Set<String> = []) {
                let props = Mirror(reflecting: value).children.compactMap(\.label)
                for prop in props {
                    guard let mutate = mutators[prop] else {
                        check(false, "digest(\(typeName).\(prop)): stored property is missing from Mirror coverage test — update contentDigest")
                        continue
                    }
                    var changed = base
                    mutate(&changed)
                    let dWith = changed.contentDigest(includeVisits: true)
                    let dWithout = changed.contentDigest(includeVisits: false)
                    if visitsOnly.contains(prop) {
                        check(dWith != baseWithVisits, "digest(\(typeName).\(prop)): changes digest when includeVisits=true")
                        check(dWithout == baseNoVisits, "digest(\(typeName).\(prop)): ignored when includeVisits=false")
                    } else {
                        check(dWith != baseWithVisits && dWithout != baseNoVisits, "digest(\(typeName).\(prop)): changes digest")
                    }
                }
            }

            verifyStruct("SessionRecord", value: base, mutators: [
                "version": { $0.version = 2 },
                "windows": { $0.windows.append(window) },
            ])
            verifyStruct("WindowRecord", value: window, mutators: [
                "favorites": { $0.windows[0].favorites.append(favTab) },
                "spaces": { $0.windows[0].spaces.append(space) },
                "currentSpace": { $0.windows[0].currentSpace = 1 },
                "frame": { $0.windows[0].frame = "{{10, 10}, {1200, 800}}" },
                "groups": { $0.windows[0].groups = [] },
                "splits": { $0.windows[0].splits = nil },
            ])
            verifyStruct("SplitRecord", value: split, mutators: [
                "layout": { $0.windows[0].splits?[0].layout = nil },
                "root": { $0.windows[0].splits?[0].root.children?.removeLast() },
            ])
            verifyStruct("SplitNodeRecord", value: splitRoot, mutators: [
                "tab": { $0.windows[0].splits?[0].root.tab = UUID() },
                "axis": { $0.windows[0].splits?[0].root.axis = "column" },
                "size": { $0.windows[0].splits?[0].root.size = 0.75 },
                "children": { $0.windows[0].splits?[0].root.children?[0].size = 0.25 },
            ])
            verifyStruct("SpaceRecord", value: space, mutators: [
                "id": { $0.windows[0].spaces[0].id = UUID() },
                "name": { $0.windows[0].spaces[0].name = "Space B" },
                "icon": { $0.windows[0].spaces[0].icon = "flame" },
                "theme": { $0.windows[0].spaces[0].theme = SpaceTheme(primary: "#ABCDEF", secondary: nil) },
                "pinned": { $0.windows[0].spaces[0].pinned = [] },
                "tabs": { $0.windows[0].spaces[0].tabs = [] },
                "selected": { $0.windows[0].spaces[0].selected = nil },
                "folders": { $0.windows[0].spaces[0].folders = [] },
                "color": { $0.windows[0].spaces[0].color = "blue" },
                "favorites": { $0.windows[0].spaces[0].favorites = [favTab] },
            ])
            verifyStruct("FolderRecord", value: folder, mutators: [
                "id": { $0.windows[0].spaces[0].folders?[0].id = UUID() },
                "name": { $0.windows[0].spaces[0].folders?[0].name = "Folder B" },
                "collapsed": { $0.windows[0].spaces[0].folders?[0].collapsed = true },
                "position": { $0.windows[0].spaces[0].folders?[0].position = 2 },
            ])
            verifyStruct("TabGroupRecord", value: group, mutators: [
                "id": { $0.windows[0].groups?[0].id = UUID() },
                "title": { $0.windows[0].groups?[0].title = "Group B" },
                "color": { $0.windows[0].groups?[0].color = .red },
                "collapsed": { $0.windows[0].groups?[0].collapsed = true },
                "surface": { $0.windows[0].groups?[0].surface = TabGroupSurface.none },
                "icon": { $0.windows[0].groups?[0].icon = "star.fill" },
            ])
            verifyStruct("SpaceTheme", value: theme, mutators: [
                "primary": { $0.windows[0].spaces[0].theme.primary = "#998877" },
                "secondary": { $0.windows[0].spaces[0].theme.secondary = nil },
            ])
            verifyStruct("TabRecord", value: baseTab, mutators: [
                "id": { $0.windows[0].spaces[0].tabs[0].id = UUID() },
                "kind": { $0.windows[0].spaces[0].tabs[0].kind = .pinned },
                "url": { $0.windows[0].spaces[0].tabs[0].url = URL(string: "https://b.example/page") },
                "homeURL": { $0.windows[0].spaces[0].tabs[0].homeURL = URL(string: "https://b.example/home") },
                "title": { $0.windows[0].spaces[0].tabs[0].title = "Title B" },
                "state": { $0.windows[0].spaces[0].tabs[0].state = stateB },
                "lastActive": { $0.windows[0].spaces[0].tabs[0].lastActive = Date(timeIntervalSinceReferenceDate: 2_000) },
                "folderID": { $0.windows[0].spaces[0].tabs[0].folderID = nil },
                "groupID": { $0.windows[0].spaces[0].tabs[0].groupID = nil },
                "visits": { $0.windows[0].spaces[0].tabs[0].visits = 9.0 },
                "bgeSmallV1": { $0.windows[0].spaces[0].tabs[0].bgeSmallV1 = Data([5, 6, 7, 8]) },
                "searchDescription": { $0.windows[0].spaces[0].tabs[0].searchDescription = "Desc B" },
                "customTitle": { $0.windows[0].spaces[0].tabs[0].customTitle = "Named B" },
            ], visitsOnly: ["visits"])

            // TabState: ensure no new stored property was added beyond its internal locks, and packing preserves digest + bytes.
            let stateProps = Set(Mirror(reflecting: stateA).children.compactMap(\.label))
            check(stateProps == Set(["content", "digestLock", "savedForm"]),
                  "digest(TabState): stored properties match expected lock fields (\(stateProps.sorted().joined(separator: ", ")))")
            let unpackedDigest = stateA.contentDigest
            let unpackedBytes = stateA.data
            TabState.packNowForTesting()
            check(stateA.storedBytes < unpackedBytes.count / 2, "digest(TabState): packs compressible state")
            check(stateA.contentDigest == unpackedDigest && stateA.data == unpackedBytes,
                  "digest(TabState): packed state keeps identical contentDigest and bytes")
            check(stateA.contentDigest != stateB.contentDigest, "digest(TabState): different bytes produce different digest")
        }

        // MARK: Suggestions

        func entry(_ url: String, visits: Int, title: String = "") -> HistoryStore.Entry {
            HistoryStore.Entry(url: URL(string: url)!, title: title, visits: visits, lastVisit: Date())
        }

        func ranking() {
            let now = Date()
            var stats = SearchPredictorStats(salt: 0x5EED)
            let repo = URL(string: "https://github.com/kite/browser")!
            for prefix in [["g", "gi"], ["g", "gi", "git"]] {
                stats.recordPick(SearchFeatures.urlKey(repo), prefixes: prefix, time: SearchTime(now))
            }
            let history = [entry("https://github.com/", visits: 200), entry("https://gist.github.com/", visits: 40),
                           entry("https://github.com/kite/browser", visits: 3)]
            let plainRows = SuggestionRanking(typed: "gi", bookmarks: nil, stats: nil).rank(history: history)
            check(plainRows.map(\.url.absoluteString) == history.map(\.url.absoluteString), "rank: without statistics history keeps its order")
            let ranked = SuggestionRanking(typed: "Gi ", bookmarks: nil, stats: stats, now: now).rank(history: history)
            check(ranked.first?.url == repo && ranked.first.map { $0.picks > 1.9 } == true,
                  "rank: the page picked twice after \"gi\" goes first (\(ranked.map(\.url.absoluteString)))")
            check(ranked.dropFirst().map(\.url.absoluteString) == ["https://github.com/", "https://gist.github.com/"],
                  "rank: the others keep their order")
            let other = SuggestionRanking(typed: "gis", bookmarks: nil, stats: stats, now: now).rank(history: history)
            check(other.map(\.url.absoluteString) == history.map(\.url.absoluteString), "rank: another prefix isn't moved")
            let later = SuggestionRanking(typed: "gi", bookmarks: nil, stats: stats, now: now.addingTimeInterval(200 * 86_400)).rank(history: history)
            check(later.first?.url.absoluteString == "https://github.com/" && later.allSatisfy { $0.picks == 0 },
                  "rank: picks decayed below the minimum (200 days) no longer move a row")
            // The ranking is cheap enough for the history queue: 1,000 bookmarks and 5 rows.
            let marks = BookmarkIndex((0..<1_000).map { ("Bookmark \($0) docs", URL(string: "https://site\($0).example/page/\($0)")!) })
            _ = marks.matches("warm", limit: 2)
            let start = CACurrentMediaTime()
            for text in ["s", "si", "sit", "site", "site5", "docs"] {
                _ = SuggestionRanking(typed: text, bookmarks: marks, stats: stats, now: now).rank(history: history)
            }
            note(String(format: "rank: %.0f µs per keystroke with 1,000 bookmarks (history queue, debug build)",
                        (CACurrentMediaTime() - start) * 1e6 / 6))
        }

        func bookmarkIndex() {
            let short = BookmarkIndex([("ww.example", URL(string: "http://w")!),
                                       ("Café", URL(string: "https://coffee.example/")!),
                                       ("東京駅", URL(string: "https://tokyo.example/")!)])
            check(short.matches("w", limit: 1).first?.url.host == "w"
                  && short.matches("cafe\u{301}", limit: 1).first?.title == "Café"
                  && short.matches("東京", limit: 1).first?.title == "東京駅",
                  "bookmarks: short hosts stay separate from the title, accented and non-Latin titles match")
            let index = BookmarkIndex([("Kite Docs", URL(string: "https://docs.kite.example/start")!),
                                       ("Other things", URL(string: "https://www.example.com/x")!),
                                       ("Swift Forums", URL(string: "https://forums.swift.org/")!),
                                       ("Script", URL(string: "javascript:alert(1)")!),
                                       ("Local", URL(string: "file:///etc/hosts")!)])
            check(index.count == 3, "bookmarks: only http(s) bookmarks are offered")
            check(index.matches("docs.k", limit: 2).map(\.title) == ["Kite Docs"], "bookmarks: the URL's start matches")
            check(index.matches("example.com/x", limit: 2).map(\.title) == ["Other things"], "bookmarks: …without www.")
            check(index.matches("kite d", limit: 2).map(\.title) == ["Kite Docs"], "bookmarks: the title's start matches")
            check(index.matches("swift fo", limit: 2).map(\.title) == ["Swift Forums"], "bookmarks: every word starting a word matches")
            check(index.matches("forums", limit: 2).map(\.title) == ["Swift Forums"], "bookmarks: a later word of the title matches")
            check(index.matches("orums", limit: 2).isEmpty, "bookmarks: the middle of a word doesn't")
            check(index.matches("t", limit: 2).isEmpty, "bookmarks: one letter matches only a start of the URL or title")
            check(index.matches("o", limit: 2).map(\.title) == ["Other things"], "bookmarks: …like this one")
            let both = SuggestionRanking(typed: "kite", bookmarks: index, stats: nil)
                .rank(history: [entry("https://kite.example/", visits: 5), entry("https://docs.kite.example/start", visits: 9)])
            check(both.map(\.url.absoluteString) == ["https://docs.kite.example/start", "https://kite.example/"]
                  && both.first?.bookmark == true && both.first?.visits == 9,
                  "bookmarks: shown above history, a page in both is one bookmark row with its visits")
            let many = BookmarkIndex((0..<5).map { ("Kite \($0)", URL(string: "https://k\($0).example/")!) })
            check(many.matches("kite", limit: SuggestionRanking.maxBookmarks).count == 2, "bookmarks: at most two rows")
        }

        /// Bookmarks.plist is encoded from a copy of the tree, off the main thread: the file must
        /// decode to the same tree, and a flush (quit) must leave the newest one in it.
        func bookmarkFile() {
            let store = BookmarkStore.shared
            store.addFolder(title: "File test")
            guard let folder = store.bar.children?.last, folder.isFolder else { check(false, "bookmarks: a folder to test with"); return }
            store.add(url: URL(string: "https://file-test.example/a?b=1&c=é")!, title: "Näme & more", to: folder)
            let file = AppPaths.support.appendingPathComponent("Bookmarks.plist")
            func saved() -> BookmarkStore.Root? {
                (try? Data(contentsOf: file)).flatMap { try? PropertyListDecoder().decode(BookmarkStore.Root.self, from: $0) }
            }
            store.flushSync()
            let back = saved()?.bar.children?.last
            let node = folder.children?.first
            check(back?.id == folder.id && back?.url == nil && back?.children?.count == 1
                  && back?.children?.first?.id == node?.id && back?.children?.first?.title == node?.title
                  && back?.children?.first?.url == node?.url && back?.children?.first?.added == node?.added,
                  "bookmarks: the file holds the tree as it is (ids, titles, addresses, dates)")
            store.remove(folder)
            store.flushSync()
            check(saved()?.bar.children?.contains { $0.id == folder.id } == false, "bookmarks: a flush writes the newest tree")
        }

        func inlineCompletion() {
            let root = Suggestion(kind: .history, title: "GitHub", subtitle: "", url: URL(string: "https://github.com/"))
            var repo = Suggestion(kind: .history, title: "Repo", subtitle: "", url: URL(string: "https://github.com/kite/browser"))
            repo.picks = 2
            let picked = BraveOmnibox.inlineCompletion(for: "gi", in: [repo, root])
            check(picked?.target.absoluteString == "https://github.com/kite/browser" && picked?.text == "github.com/kite/browser",
                  "inline: the page picked twice for the prefix completes inline (\(picked?.text ?? "-"))")
            repo.picks = 1
            let once = BraveOmnibox.inlineCompletion(for: "gi", in: [repo, root])
            check(once?.target.absoluteString == "https://github.com/", "inline: one pick ranks the row but the host root still completes")
        }

        func engineRows() async {
            let privateModel = BrowserModel(isPrivate: true)
            let titles = ["Café", "other", "東京駅", "CAFE\u{301}", "Café 👩‍💻", "CAFÉ"]
            privateModel.currentSpace.tabs = titles.enumerated().map { index, title in
                Tab(url: URL(string: "https://example.test/" + (index == 1 ? "CaFe" : "page")),
                    title: title, isPrivate: true)
            }
            for query in ["cafe\u{301}", "cafe", "東京", "👩‍💻", "test", "unmatched"] {
                let needle = query.lowercased()
                let expected = privateModel.allTabs.filter {
                    $0.title.lowercased().contains(needle) || ($0.url?.absoluteString.lowercased().contains(needle) ?? false)
                }.prefix(3)
                var initial: [Suggestion] = []
                SuggestionEngine().query(query, model: privateModel, includeTabs: true) { initial = $0 }
                check(initial.compactMap(\.tab).elementsEqual(expected), "engine: open tabs match in order for \(query)")
            }
            let url = URL(string: "https://bm.kiteappside.example/")!
            BookmarkStore.shared.add(url: url, title: "Kiteappside Bookmark")
            defer { BookmarkStore.shared.remove(url: url) }
            for isPrivate in [false, true] {
                let model = BrowserModel(isPrivate: isPrivate)
                let engine = SuggestionEngine()
                var last: [Suggestion] = []
                engine.query("kiteappside", model: model, includeTabs: false) { last = $0 }
                let end = Date().addingTimeInterval(3)
                while Date() < end, !last.contains(where: \.isBookmark) { await sleep(0.05) }
                let row = last.first { $0.isBookmark }
                check(row?.url == url && row?.kind == .history,
                      "engine: a matching bookmark is a row (\(isPrivate ? "private" : "normal") window)")
            }
        }

        func warmUp() async {
            let previousMode = Preferences.shared.performanceMode
            let previousSuggestions = Preferences.shared.searchSuggestions
            let previousTransport = SuggestionEngine.warmTransport
            Predict.ignoresNetwork = true
            defer {
                SuggestionEngine.warmTransport = previousTransport
                Preferences.shared.performanceMode = previousMode
                Preferences.shared.searchSuggestions = previousSuggestions
            }
            var preconnects: [URL] = [], heads: [URLRequest] = []
            SuggestionEngine.warmTransport = .init(preconnect: { url, _ in preconnects.append(url) },
                                                   head: { heads.append($0) })
            let normal = BrowserModel(isPrivate: false)
            let privateModel = BrowserModel(isPrivate: true)
            Preferences.shared.searchSuggestions = true

            Preferences.shared.performanceMode = .efficiency
            SuggestionEngine.resetWarmUpForTesting()
            SuggestionEngine.barOpened(in: normal)
            check(preconnects.isEmpty && heads.isEmpty, "warm: Efficiency sends nothing when a bar opens")

            Preferences.shared.performanceMode = .performance
            guard Predict.allowed else {
                note("warm: preloading isn't allowed on this Mac now (Low Power Mode or heat): warm-up checks skipped")
                return
            }
            SuggestionEngine.barOpened(in: privateModel)
            check(preconnects.isEmpty && heads.isEmpty, "warm: a private window sends nothing")
            let engineChoice = Preferences.shared.searchEngine
            SuggestionEngine.barOpened(in: normal)
            check(preconnects.map { $0.host } == [engineChoice.searchURL("").host], "warm: the search engine is preconnected when the bar opens")
            check(heads.count == 1 && heads.first?.httpMethod == "HEAD" && heads.first?.url == engineChoice.suggestURL(""),
                  "warm: one HEAD to the suggestion endpoint with an empty query (\(heads.first?.url?.absoluteString ?? "-"))")
            let query = heads.first?.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems ?? []
            check(query.allSatisfy { $0.name != "q" && $0.name != "query" || ($0.value ?? "").isEmpty },
                  "warm: nothing typed is in the request")
            check(heads.first?.cachePolicy == .reloadIgnoringLocalCacheData && heads.first?.timeoutInterval == 1,
                  "warm: the HEAD skips the cache and gives up after 1 s")
            SuggestionEngine.barOpened(in: normal)
            check(heads.count == 1, "warm: at most one suggestion warm-up per 30 s")
            Preferences.shared.searchSuggestions = false
            SuggestionEngine.resetWarmUpForTesting()
            SuggestionEngine.barOpened(in: normal)
            check(heads.count == 1, "warm: with search suggestions off the suggestion host isn't contacted")

            let web = WebEngine.shared
            let window = app.openWindow(model: normal)
            web.dropSpareWebView()
            window.showCommandBar(.currentTab)
            await sleep(0.1)
            check(!web.hasSpareWebView, "warm: editing the current URL starts no spare")
            window.showCommandBar(.newTab)
            await sleep(0.2)
            check(web.hasSpareWebView, "warm: the new-tab bar prepares a process before typing")
            web.dropSpareWebView()
            window.showCommandBar(.split)
            web.dropSpareWebView()
            await sleep(0.1)
            check(!web.hasSpareWebView, "warm: a drop cancels a pending spare")
            window.window?.close()

            // The statistics load at bar open; private windows never get them.
            let end = Date().addingTimeInterval(3)
            while Date() < end, SearchPredictor.pickStats(in: normal) == nil { await sleep(0.05) }
            check(SearchPredictor.pickStats(in: normal) != nil, "stats: opening the bar loads the pick statistics (Performance)")
            check(SearchPredictor.pickStats(in: privateModel) == nil, "stats: a private window never reads them")
            let count = SearchPredictor.shared.statsForTesting?.count
            let engine = SuggestionEngine()
            engine.query("gi", model: privateModel, includeTabs: false) { _ in }
            SearchPredictor.barChanged([Suggestion(kind: .history, title: "x", subtitle: "", url: URL(string: "https://github.com/"))],
                                       typed: "gi", in: privateModel)
            SearchPredictor.barCommitted(Suggestion(kind: .history, title: "x", subtitle: "", url: URL(string: "https://github.com/")),
                                         in: privateModel)
            await sleep(0.3)
            check(SearchPredictor.shared.statsForTesting?.count == count, "stats: typing and opening in a private window counts nothing")
            Preferences.shared.performanceMode = .efficiency
            check(SearchPredictor.pickStats(in: normal) == nil, "stats: Efficiency drops them (rows keep history order)")
        }
    }
}
#endif
