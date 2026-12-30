#if DEBUG
import AppKit
import LoginSyncKit
import OSLog
import SQLite3
import WebKit

/// Privacy cases: what Kite keeps, sends, or leaves readable for others.
extension PrivacyRegression {
    private typealias Support = PrivacySupport

    static let dataCases: [RegressionCase] = [
        RegressionCase("01398710 clear-history-forgets", "Clearing all history from the menu, the History page or an agent kept what preloading had learned from it") { t in
            let learned = Predict.directory.appendingPathComponent("regression.learned")
            let window = t.window()
            guard let history = await t.tab("kite://history", in: window) else { return }
            @MainActor func forgets(_ way: String, _ clear: () async -> Void) async {
                try? Data("x".utf8).write(to: learned)
                guard t.check(FileManager.default.fileExists(atPath: learned.path), "something is learned") else { return }
                await clear()
                t.check(!FileManager.default.fileExists(atPath: learned.path), "\(way) forgets what was learned")
            }
            await forgets("History ▸ Clear") { t.app.clearHistory(nil) }
            await forgets("the History page") { t.equal(await Support.command(history, "history.clear"), "ok", "history.clear") }
            await forgets("an agent's history_delete") { t.check(!(await AgentTools().call("history_delete", ["all": true])).isError, "history_delete") }
        },
        RegressionCase("62adfeb4 bookmark-all-sign-in", "Bookmark All Tabs saved the user name and password written in an address") { t in
            let port = await t.pages("<p>page</p>")
            let window = t.window()
            for path in ["one", "two"] { _ = await t.tab("http://user:hunter2@127.0.0.1:\(port)/\(path)", in: window) }
            t.check(window.model.allTabs.contains { $0.url?.password == "hunter2" }, "a tab keeps the sign-in it was given")
            TabContextMenu.bookmarkAllTabs(window)
            guard let sheet = window.window?.attachedSheet else { t.check(false, "the sheet"); return }
            window.window?.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            @MainActor func folder() -> BookmarkStore.Node? { BookmarkStore.shared.bar.children?.last { $0.isFolder && $0.title == "New folder" } }
            guard t.check(await t.until { folder() != nil }, "a folder is made"), let made = folder() else { return }
            t.afterwards { BookmarkStore.shared.remove(made) }
            let saved = (made.children ?? []).compactMap { $0.url?.absoluteString }.sorted()
            t.equal(saved, ["http://127.0.0.1:\(port)/one", "http://127.0.0.1:\(port)/two"], "the saved addresses")
        },
        RegressionCase("63761a26 bench-folder", "A benchmark run with KITE_PROFILE_DIR counted as the user's own Kite and wrote to ~/Downloads", timeout: 40) { t in
            if Support.isApart {
                let folder = ProcessInfo.processInfo.environment["KITE_PROFILE_DIR"] ?? "?"
                t.check(AppPaths.isOverridden, "a run with KITE_PROFILE_DIR is an isolated one")
                t.equal(AppPaths.downloads.path, folder + "/Downloads", "its downloads folder")
                t.equal(Preferences.shared.resolvedDownloadFolder.path, folder + "/Downloads", "where a download goes")
                return
            }
            // The home folder is a throwaway one too: a run that gets this wrong still finds nothing of the user's.
            let folder = t.folder(), home = t.folder()
            let result = await Support.runApart("63761a26 bench-folder", [], environment: ["KITE_PROFILE_DIR": folder.path, "CFFIXED_USER_HOME": home.path, "HOME": home.path], t)
            t.check(result.ok, "the isolated run", String(result.log.suffix(600)))
        },
        RegressionCase("63761a26 quit-clears-history", "History cleared just before ⌘Q stayed on disk", timeout: 40) { t in
            guard Support.isApart else {
                let result = await Support.runApart("63761a26 quit-clears-history", ["-KiteDataDir", t.folder().path], t)
                t.check(result.ok, "the run that quits", String(result.log.suffix(600)))
                return
            }
            let store = HistoryStore.shared, file = AppPaths.support.appendingPathComponent("History.sqlite")
            store.recordVisit(url: URL(string: "https://first.example/")!, title: "first")
            guard t.check(await t.until(15) { Support.number(file, "SELECT count(*) FROM visits") > 0 }, "history has a page") else { return }
            for index in 0..<3000 { store.recordVisit(url: URL(string: "https://busy.example/\(index)")!, title: "busy") }
            store.clear()
            t.check(t.app.applicationShouldTerminate(NSApp) == .terminateNow, "Kite may quit")
            t.equal(Support.number(file, "SELECT count(*) FROM visits"), 0, "pages on disk when Kite quits")
        },
        RegressionCase("63761a26 delete-while-sending", "Delete shared data ran together with an upload, which stored usage data under the old id afterwards", timeout: 40) { t in
            // In a Kite of its own: the server's address is read once per run.
            guard Support.isApart else {
                for first in ["send", "delete"] {
                    let result = await Support.runApart("63761a26 delete-while-sending", ["-KiteDataDir", t.folder().path, "-KitePrivacyFirst", first], t)
                    t.check(result.ok, "the run that starts with \(first)", String(result.log.suffix(600)))
                }
                return
            }
            guard let (server, port) = await t.server({ _, _ in SelfTestHTTPServer.Response() }) else { return }
            server.holdsTLS = true   // every request stays on its way
            let selector = NSSelectorFromString("objectForInfoDictionaryKey:")
            guard Support.replace(Bundle.self, selector, t, { original in
                let call = unsafeBitCast(original, to: (@convention(c) (AnyObject, Selector, NSString) -> AnyObject?).self)
                let block: @convention(block) (AnyObject, NSString) -> AnyObject? = { bundle, key in
                    key == "KiteImproveURL" ? "https://127.0.0.1:\(port)" as NSString : call(bundle, selector, key)
                }
                return block
            }), t.check(ImproveKite.endpoint?.port == Int(port), "Kite's server is the test's") else { return }
            t.setDefault(ImproveKite.telemetryKey, true)
            t.setDefault("improve.installID", "00000000-0000-0000-0000-000000000000")
            let improve = ImproveKite.shared
            var refusal: String?
            @MainActor func delete() { improve.deleteSharedData { refusal = $0 ?? "deleted" } }
            let sends = LaunchArguments.string("KitePrivacyFirst") == "send"
            if sends { improve.tick() } else { delete() }
            guard t.check(await t.until { server.tlsAttempts == 1 }, "the first request is on its way") else { return }
            if sends { delete() } else { improve.tick() }
            await t.sleep(0.6)
            t.equal(server.tlsAttempts, 1, "requests at the same time")
            if sends { t.check(refusal?.contains("sending") == true, "deleting is refused, with the reason", refusal ?? "no answer") }
        },
        RegressionCase("63761a26 saved-page-quarantine", "A saved page wasn't marked as coming from the web, so Gatekeeper never checked it") { t in
            let port = await t.pages("<p>saved</p>")
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: t.window()), let view = tab.webView else { return }
            let folder = t.folder()
            for (format, name) in [(SavePage.Format.html, "page.html"), (.archive, "page.webarchive")] where format == .html || !view.isChromium {
                let file = folder.appendingPathComponent(name)
                let saved = await withCheckedContinuation { done in SavePage.write(view, as: format, to: file) { done.resume(returning: $0) } }
                t.check(saved, "\(name) is saved")
                let marks = (try? file.resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties
                t.check(marks?[kLSQuarantineTypeKey as String] as? String == kLSQuarantineTypeWebDownload as String, "\(name) is quarantined", "\(marks ?? [:])")
            }
        },
        RegressionCase("63761a26 agent-load-times", "How long agents' pages took to load fed what preloading learns about the user") { t in
            let port = await t.server { _, _ in var page = Support.page("<p>slow</p>"); page.delay = 0.4; return page }?.1 ?? 0
            let window = t.window()
            guard await Support.usePreloader(t, window, port) else { return }
            guard t.check(await t.until { NavJournal.shared.salt != nil }, "the learning is on") else { return }
            let url = URL(string: "http://127.0.0.1:\(port)/page")!, allocator = SlotAllocator.shared
            @MainActor func known() -> Double? { allocator.policy.stats.hostLoads[Int64(bitPattern: allocator.hostKey(url))] }
            let before = known()
            @MainActor func load(agent: String?) async {
                let tab = window.model.newTab(url: nil)
                tab.agentClient = agent
                tab.load(url)
                t.check(await t.until { tab.committedURL == url && tab.webView?.isLoading == false }, "the page loads")
                await t.sleep(0.1)
            }
            await load(agent: "Regression agent")
            t.check(known() == before, "an agent's page teaches nothing", "\(before ?? -1) → \(known() ?? -1)")
            await load(agent: nil)
            t.check(known() != before, "the user's page does")
        },
        RegressionCase("6d1d1d77 clear-history-failure", "Clearing history said it worked when it failed") { t in
            let store = HistoryStore.shared, file = AppPaths.support.appendingPathComponent("History.sqlite")
            store.recordVisit(url: URL(string: "https://kept.example/")!, title: "kept")
            store.flushSync()
            var lock: OpaquePointer?
            sqlite3_open(file.path, &lock)
            t.equal(sqlite3_exec(lock, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK, "another process is writing")
            @MainActor func clear() async -> (Any?, String?) {
                await withCheckedContinuation { done in
                    _ = FeatureBridge.handle("browsingData.clear", ["history": true, "hours": 0], controller: nil, webView: nil) { done.resume(returning: ($0, $1)) }
                }
            }
            let failed = await clear()
            sqlite3_exec(lock, "ROLLBACK", nil, nil, nil)
            sqlite3_close(lock)
            t.check(failed.0 as? Bool == false && failed.1 != nil, "a clear that failed is reported", "\(failed)")
            let done = await clear()
            t.check(done.0 as? Bool == true && done.1 == nil, "one that worked too", "\(done)")
        },
        RegressionCase("6d1d1d77 list-icons-stay-local", "The Bookmarks page contacted every site in it for its icon") { t in
            guard let (server, port) = await t.server({ _, _ in Support.page("") }) else { return }
            let name = "regression \(UUID().uuidString)"
            BookmarkStore.shared.add(url: URL(string: "http://127.0.0.1:\(port)/article")!, title: name)
            ReadingList.shared.add(url: URL(string: "http://127.0.0.1:\(port)/later")!, title: name)
            t.afterwards {
                for node in BookmarkStore.shared.all() where node.title == name { BookmarkStore.shared.remove(node) }
                for item in ReadingList.shared.items where item.title == name { ReadingList.shared.remove(item.id) }
            }
            let window = t.window()
            for page in ["kite://bookmarks", "kite://bookmarks?id=reading-list"] {
                guard let tab = await t.tab(page, in: window) else { return }
                var shown = false
                for _ in 0..<60 where !shown {
                    shown = await Support.call(tab, "return document.body.innerText.includes('\(name)') && !!document.querySelector('.item .fav')") == "1"
                    if !shown { await t.sleep(0.05) }
                }
                t.check(shown, "\(page) lists it")
            }
            await t.sleep(0.4)
            t.equal(server.receivedRequests.count + server.tlsAttempts, 0, "requests to the listed site")
        },
        RegressionCase("74a36e93 log-names", "Synced sites' names were readable in the system log", timeout: 40) { t in
            guard Support.isApart else {
                let folder = t.folder()
                let result = await Support.runApart("74a36e93 log-names", ["-KiteDataDir", folder.path, "-KiteLoginSyncFolder", folder.path + "/cloud"], t)
                t.check(result.ok, "the run that syncs", String(result.log.suffix(600)))
                return
            }
            let site = "regression-secret.example", start = Date()
            LoginSync.shared.enabled = true
            guard let engine = LoginSync.shared.engine else { t.check(false, "sync runs"); return }
            engine.log?("received \(site)")
            engine.onRejected?(site)
            var lines: [String] = []
            for _ in 0..<4 where lines.count < 2 {
                await t.sleep(0.4)   // each look reads the whole log of this process
                guard let store = try? OSLogStore(scope: .currentProcessIdentifier),
                      let entries = try? store.getEntries(at: store.position(date: start), matching: NSPredicate(format: "category == 'LoginSync'")) else { continue }
                lines = entries.map(\.composedMessage)
            }
            t.check(lines.contains { $0.contains("sign in again") }, "the log has the entries", "\(lines)")
            t.check(!lines.contains { $0.contains(site) }, "none names the site", "\(lines)")
        },
        RegressionCase("81f1fbac forget-during-write", "A search statistics write in flight put the file back after Forget") { t in
            let folder = t.folder(), files = SearchPredictorFiles(directory: folder), time = SearchTime(Date())
            var stats = SearchPredictorStats(salt: 7)
            for index in 0..<20_000 { stats.recordPick("https://site\(index).example/", prefixes: ["s\(index)"], time: time) }
            var back = 0
            for round in 0..<40 {
                files.writeStats(stats)
                usleep(UInt32(round * 400))   // forgets at every moment of the write
                files.invalidate()
                for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: file) }
                files.drainForTesting()
                if (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == false { back += 1 }
                for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: file) }
            }
            t.equal(back, 0, "times the file came back")
        },
        RegressionCase("865eb57a icon-cookies", "Icon requests kept a cookie jar of their own, which nothing ever cleared") { t in
            guard let (server, port) = await t.server({ path, _ in
                switch path {
                case "/": Support.page("<link rel=icon href='/declared.png'><p>icons</p>")
                case "/declared.png": SelfTestHTTPServer.Response(type: "image/png", body: Data("no picture".utf8), headers: ["Set-Cookie": "icon=tracked; Path=/"])
                default: SelfTestHTTPServer.Response(status: "404 Not Found")
                }
            }) else { return }
            guard await t.tab("http://127.0.0.1:\(port)/", in: t.window()) != nil else { return }
            // The declared icon can't be read, so Kite asks for the site's other one (Chromium asks for icons too, as a browser).
            @MainActor func asked(_ path: String) -> String? { server.receivedRequests.last { $0.hasPrefix("GET \(path) ") && !$0.contains("Mozilla") } }
            guard t.check(await t.until { asked("/declared.png") != nil && asked("/favicon.ico") != nil }, "both icons are asked for") else { return }
            t.check(asked("/favicon.ico")?.lowercased().contains("\r\ncookie:") == false, "the second request sends back no cookie")
        },
        RegressionCase("9c00580d own-data-store", "A run with its own data folder used the user's real cookies and cache") { t in
            t.check(AppPaths.isOverridden, "this run has its own folder")
            t.check(!Profiles.dataStore.isPersistent, "its website data is its own")
            let store = t.window().model.newTab(url: URL(string: "about:blank")).makeWebView().configuration.websiteDataStore
            t.check(!store.isPersistent, "so is a tab's")
        },
        RegressionCase("b5d84686 agent-zoom", "An agent's zoom in a private window wrote the site's name to disk") { t in
            let port = await t.pages("<p>zoom</p>")
            let window = t.window(isPrivate: true)
            AgentTools.agentModels.append(WeakBox(window.model))
            guard let tab = await t.tab("http://localhost:\(port)/", in: window) else { return }
            t.afterwards { SiteSettings.shared.setZoom(1, for: "localhost"); SiteSettings.shared.forgetPrivate() }
            let tools = AgentTools()
            let answer = await tools.call("set_zoom", ["tab": tools.number(tab), "zoom": 1.5])
            t.check(!answer.isError && SiteSettings.shared.zoom(for: "localhost", isPrivate: true) == 1.5, "the zoom is set for the private session", "\(answer.content)")
            t.check((UserDefaults.standard.dictionary(forKey: "siteZoom") ?? [:])["localhost"] == nil, "nothing about the site is saved")
        },
        RegressionCase("b5d84686 import-copy-mode", "Copies of another browser's data were readable by other users of the Mac during an import") { t in
            let source = t.folder().appendingPathComponent("History")
            try? Data("rows".utf8).write(to: source)
            guard let copy = try? BrowserImport.copyDatabase(source) else { t.check(false, "the copy"); return }
            let folder = copy.deletingLastPathComponent()
            t.afterwards { try? FileManager.default.removeItem(at: folder) }
            let mode = (try? FileManager.default.attributesOfItem(atPath: folder.path))?[.posixPermissions] as? Int ?? 0
            t.equal(String(mode, radix: 8), "700", "the copy's folder")
        },
        RegressionCase("b5d84686 private-typing", "Typing in a private window sent every keystroke to the search engine and opened connections to guessed sites") { t in
            let suggestions = Preferences.shared.searchSuggestions, mode = Preferences.shared.performanceMode
            t.afterwards {
                Preferences.shared.searchSuggestions = suggestions
                Preferences.shared.performanceMode = mode
            }
            guard let requests = Support.holdSuggestionRequests(t) else { return }
            Preferences.shared.searchSuggestions = true
            Preferences.shared.performanceMode = .performance
            let port = await t.pages("<p>typing</p>")
            let window = t.window(isPrivate: true)
            guard await t.tab("http://127.0.0.1:\(port)/", in: window) != nil else { return }
            let engine = SuggestionEngine(), connections = Preconnect.count
            engine.query("secret words", model: window.model, includeTabs: false) { _ in }
            await t.sleep(0.4)
            t.equal(requests.urls, [], "suggestion requests")
            t.equal(Preconnect.count, connections, "connections opened")
            // In a normal window (no connections in Efficiency) the words do go out.
            Preferences.shared.performanceMode = .efficiency
            engine.query("public words", model: BrowserModel(isPrivate: false), includeTabs: false) { _ in }
            t.check(requests.urls.count == 1, "a normal window asks for suggestions")
        },
        RegressionCase("b5d84686 view-source-redirect", "View Source sent a site's cookies on to another site after a redirect") { t in
            guard let (server, port) = await t.server({ path, headers in
                path == "/start" ? SelfTestHTTPServer.Response(status: "302 Found", headers: ["Location": "http://localhost:\(headers["host"]?.split(separator: ":").last ?? "0")/end"])
                    : Support.page("<p>end</p>")
            }) else { return }
            let store = WKWebsiteDataStore.nonPersistent()
            t.afterwards { _ = store }   // one that goes away answers nothing
            await Support.setCookie("session", "secret", host: "127.0.0.1", in: store)
            let result = await withCheckedContinuation { done in
                SourceFetcher.fetch(URL(string: "http://127.0.0.1:\(port)/start")!, dataStore: store) { result, _ in done.resume(returning: result) }
            }
            t.check(result?.text.contains("<p>end</p>") == true, "the source arrives")
            @MainActor func request(_ path: String) -> String { server.receivedRequests.first { $0.hasPrefix("GET \(path) ") } ?? "" }
            t.check(request("/start").contains("session=secret"), "the page's own site gets its cookie")
            t.check(!request("/end").isEmpty && !request("/end").contains("session=secret"), "the other site doesn't")
        },
        RegressionCase("b5d84686 symlinked-folder", "A symlink in the data folder's place had the folder it points to made private", timeout: 40) { t in
            if Support.isApart { t.check(FileManager.default.fileExists(atPath: AppPaths.support.path), "Kite starts"); return }
            @MainActor func mode(_ url: URL) -> String { String((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int ?? 0, radix: 8) }
            for linked in [true, false] {
                let data = t.folder(), support = data.appendingPathComponent("Support"), target = linked ? t.folder() : support
                try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                chmod(target.path, 0o755)
                if linked { try? FileManager.default.createSymbolicLink(at: support, withDestinationURL: target) }
                let result = await Support.runApart("b5d84686 symlinked-folder", ["-KiteDataDir", data.path], t)
                t.check(result.ok, "the run with that folder", String(result.log.suffix(600)))
                t.equal(mode(target), linked ? "755" : "700", linked ? "the folder behind the link" : "a real data folder")
            }
        },
    ]
}
#endif
