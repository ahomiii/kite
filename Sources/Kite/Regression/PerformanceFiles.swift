#if DEBUG
import AppKit
import LoginSyncKit
import SQLite3
import WebKit

// Files and answers of any size: read on another thread, within a limit, once.
extension PerformanceRegression {
    static let files: [RegressionCase] = [
        RegressionCase("1122ebdb endless-icon", "A page's huge or endless icon was read into Kite's memory whole") { t in
            guard let server = await t.endless(["/favicon.ico"], type: "image/x-icon") else { return }
            FaviconStore.shared.prefetch(URL(string: "http://127.0.0.1:\(server.port)/")!) { _ in }
            let closed = await t.until(8) { server.closed == 1 }
            t.check(server.started == 1 && closed, "Kite hangs up on an icon without an end", "\(server.sent >> 20) MB sent")
            t.check(server.sent < 24 << 20, "soon after the 1 MB an icon may have (the rest is the sockets' buffers)", "\(server.sent >> 20) MB sent")
        },

        RegressionCase("63761a26 endless-source", "View Source or Save As of a tab showing a video held the whole file in memory", timeout: 60) { t in
            guard let server = await t.endless(["/page"], type: "text/html") else { return }
            var result: SourceFetcher.Result?, failure: String?
            SourceFetcher.fetch(URL(string: "http://127.0.0.1:\(server.port)/page")!, dataStore: Profiles.dataStore) { (result, failure) = ($0, $1) }
            _ = await t.until(50) { result != nil || failure != nil }
            t.check(result?.truncated == true && result?.raw.count == SourceFetcher.limit, "an answer without an end is cut at the limit", "\(result?.raw.count ?? -1) bytes, \(failure ?? "no error")")
            t.check(await t.until(5) { server.closed == 1 }, "and the connection closed")
        },

        RegressionCase("63761a26 endless-playlist", "A page streaming an endless playlist filled Kite's memory while its video played") { t in
            guard let server = await t.endless(["/live.m3u8"], type: "application/vnd.apple.mpegurl", start: "#EXTM3U\n") else { return }
            let page = URL(string: "http://127.0.0.1:\(server.port)/")!
            let http = VideoNativeHTTP(context: VideoNativeContext(pageURL: page, userAgent: "Kite"))
            t.afterwards { http.invalidate() }
            var message = "it returned"
            do { _ = try await http.fetchData(url: page.appendingPathComponent("live.m3u8"), maxBytes: 1 << 20) } catch { message = "\(error)" }
            t.check(message.contains("exceeded the allowed size"), "a playlist over the limit is refused", message)
            let closed = await t.until(3) { server.closed == server.started }
            t.check(closed && server.sent < 24 << 20 * max(1, server.started), "hung up on soon after the limit", "\(server.sent >> 20) MB in \(server.started) tries")
        },

        RegressionCase("c2446b9a endless-frame-fetch", "Video data read through the page could fill memory without limit", engine: .webkit) { t in
            guard let server = await t.endless(["/segment"], type: "video/mp2t", other: "<title>player</title>") else { return }
            let window = t.window(), page = "http://127.0.0.1:\(server.port)/"
            guard let tab = await t.tab(page, in: window), let view = tab.webView else { return }
            var failed = false
            do { _ = try await VideoSniffer.fetchBytes(in: view, frame: nil, page: view.url!, url: URL(string: page + "segment")!, maxBytes: 1 << 20) } catch { failed = true }
            t.check(failed, "a body over the limit is an error")
            t.check(await t.until(4) { server.closed == server.started && server.started > 0 }, "and is not read on", "\(server.closed) of \(server.started) closed, \(server.sent >> 20) MB")
        },

        RegressionCase("c2446b9a playlist-copy-stops", "A video's endless playlist was buffered a second time for as long as it played", engine: .webkit, timeout: 30) { t in
            guard let server = await t.endless(["/live"], type: "application/vnd.apple.mpegurl", start: "#EXTM3U\n", other: "<title>player</title>", pause: 2) else { return }
            t.setDefault(VideoDownloadPrefs.enabledKey, true)
            // Kite reads a copy of the playlist; the page itself never stops a read.
            let count = "window.stopped = 0; const old = ReadableStreamDefaultReader.prototype.cancel; ReadableStreamDefaultReader.prototype.cancel = function () { window.stopped++; return old.call(this); };"
            let view = t.plainView([]) {
                $0.userContentController.addUserScript(WKUserScript(source: count, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
                VideoSniffer.install(on: $0.userContentController)
            }
            guard await t.load(view, "http://127.0.0.1:\(server.port)/") else { return }
            let found = try? await view.callAsyncJavaScript("""
                const reader = (await fetch('/live')).body.getReader();
                const { value } = await reader.read();
                const start = performance.now();
                while (!window.stopped && performance.now() - start < 6000) await new Promise(done => setTimeout(done, 50));
                const more = await reader.read();
                return [value.length > 0, window.stopped, !more.done];
                """, arguments: [:], in: nil, contentWorld: .page) as? [Any]
            t.check((found?.first as? NSNumber)?.boolValue == true, "the page reads its playlist")
            t.check(found?.count == 3 && (found?[1] as? NSNumber)?.intValue == 1, "Kite stops reading its copy at the limit", "\(String(describing: found))")
            t.check((found?.last as? NSNumber)?.boolValue == true, "the page can go on")
        },

        RegressionCase("c2446b9a dash-segments-capped", "A DASH manifest with hundreds of representations could exhaust memory", engine: .webkit, timeout: 90) { t in
            // 24 representations of 20,000 segments, 480,000 in all.
            let reps = (0..<24).map { "<Representation id=\"r\($0)\" bandwidth=\"\(1000 + $0)\" width=\"640\" height=\"\(100 + $0)\" codecs=\"avc1.4d401e\"/>" }.joined()
            let manifest = """
            <?xml version="1.0"?><MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT80000S"><Period><AdaptationSet mimeType="video/mp4">
            <SegmentTemplate media="s.m4s" initialization="i.mp4" timescale="1" startNumber="1"><SegmentTimeline><S t="0" d="4" r="19999"/></SegmentTimeline></SegmentTemplate>
            \(reps)</AdaptationSet></Period></MPD>
            """
            let page = URL(string: "http://127.0.0.1:1/")!
            let context = VideoNativeContext(pageURL: page, userAgent: "Kite")
            guard let asset = try? await VideoNativeEngine.inspectDASH(url: page.appendingPathComponent("a.mpd"), inlineManifest: manifest, title: "D", context: context) else {
                t.check(false, "the manifest is read"); return
            }
            t.equal(asset.variants.first?.formats.count, 20, "no representation is expanded after 400,000 segments")
        },

        RegressionCase("f5e3fc4c import-off-main", "Importing from another browser read its files on the main thread and froze the window", timeout: 30) { t in
            let home = t.folder(), chrome = home.appendingPathComponent("Library/Application Support/Google/Chrome")
            try? FileManager.default.createDirectory(at: chrome.appendingPathComponent("Default"), withIntermediateDirectories: true)
            let bookmarks = #"{"roots":{"bookmark_bar":{"children":[],"type":"folder","name":"B"},"other":{"children":[],"type":"folder","name":"O"}}}"#
            try? Data(bookmarks.utf8).write(to: chrome.appendingPathComponent("Default/Bookmarks"))
            // A large file of the browser's, to tell who reads it.
            let state = Data(("{\"profile\":{\"info_cache\":{\"Default\":{\"name\":\"One\"}}},\"more\":[" + (0..<200_000).map { "{\"n\":\"\($0)\"}" }.joined(separator: ",") + "]}").utf8)
            try? state.write(to: chrome.appendingPathComponent("Local State"))
            let reading = PerfClock.mainCPU { _ = try? JSONSerialization.jsonObject(with: state) }
            BrowserImport.testRoot = home
            t.afterwards { BrowserImport.testRoot = nil }
            var outcome: BrowserImport.Outcome?
            let held = PerfClock.mainCPU { BrowserImport.run(sourceID: "chrome/Default", bookmarks: true, history: false) { outcome = $0 } }
            t.check(await t.until(20) { outcome != nil }, "the import ends")
            t.check(outcome != nil && outcome?.error == nil, "it found the browser's profile", "\(String(describing: outcome?.error))")
            t.check(held < reading / 4, "the main thread reads none of its files", String(format: "%.1f ms, the file takes %.1f ms", held, reading))
        },

        RegressionCase("81f1fbac predictor-files", "Typing could wait for the search predictor's files") { t in
            let files = SearchPredictorFiles(directory: t.folder())
            guard let disk = t.stored(files, "ioLock") as? NSLock else { return }
            // A slow read or write: whoever does one holds this lock meanwhile.
            let holding = PerfCount(), loaded = PerfCount()
            Thread.detachNewThread { disk.lock(); holding.add(); usleep(1_200_000); disk.unlock() }
            guard t.check(await t.until(1) { holding.value == 1 }, "the disk is busy") else { return }
            let start = PerfClock.now()
            _ = files.generationToken
            files.loadStats { _ in loaded.add() }
            files.writeStats(SearchPredictorStats(salt: 7))
            let held = PerfClock.now() - start
            t.check(held < 0.5, "what the main thread asks meanwhile doesn't wait for it", String(format: "%.2f s", held))
            t.check(await t.until(6) { loaded.value == 1 }, "the read ends")
        },
    ]

    static let stores: [RegressionCase] = [
        RegressionCase("63761a26 last-session-once", "Opening the History menu decoded the whole last session each time") { t in
            let url = SessionStore.lastSessionURL, before = try? Data(contentsOf: url)
            t.afterwards { if let before { try? before.write(to: url) } else { try? FileManager.default.removeItem(at: url) } }
            @MainActor func session(_ count: Int) -> ([UUID], Data)? {
                let tabs = (0..<count).map { TabRecord(id: UUID(), kind: .normal, url: URL(string: "https://s\($0).kite-regression.example/"), homeURL: nil, title: "Tab \($0)", state: nil, lastActive: Date()) }
                let space = SpaceRecord(id: UUID(), name: "S", icon: "", theme: .default, pinned: [], tabs: tabs, selected: nil)
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                let record = SessionRecord(windows: [WindowRecord(favorites: [], spaces: [space], currentSpace: 0, frame: nil)])
                return (try? encoder.encode(record)).flatMap(SessionFile.compressed).map { (tabs.map(\.id), $0) }
            }
            guard let (ids, data) = session(1500), let (others, otherData) = session(3) else { t.check(false, "a session"); return }
            try? data.write(to: url)
            let store = SessionStore()
            var found: [UUID] = []
            let first = PerfClock.mainCPU { found = store.lastSessionTabIDs().flatMap { $0 } }
            t.check(found == ids, "the last session's tabs", "\(found.count)")
            let again = PerfClock.mainCPU { for _ in 0..<5 { found = store.lastSessionTabIDs().flatMap { $0 } } }
            t.check(found == ids && again < first / 2, "asked five times more: not decoded again", String(format: "%.1f ms, then %.1f ms for five", first, again))
            try? otherData.write(to: url)
            t.check(store.lastSessionTabIDs().flatMap { $0 } == others, "a new file is read")
        },

        RegressionCase("e9393900 missing-icon-remembered", "Typing an address or opening a bookmark menu looked on the disk again for every site without an icon") { t in
            let store = FaviconStore()
            let page = URL(string: "https://no-icon.kite-regression.example/")!
            let file = store.folderForTesting.appendingPathComponent("no-icon.kite-regression.example.rgba")
            t.afterwards { try? FileManager.default.removeItem(at: file) }
            t.check(store.cachedIcon(for: page) == nil, "no icon")
            // One that appears behind the store's back is seen only by a look at the disk.
            try? Data((0..<FaviconStore.rawByteCount).map { UInt8($0 % 4 == 3 ? 255 : $0 % 251) }).write(to: file)
            t.check(store.cachedIcon(for: page) == nil, "asked again: the disk is left alone")
            store.iconsImported()
            t.check(store.cachedIcon(for: page) != nil, "after an import it is looked for")
        },

        RegressionCase("fb804158 icons-without-network", "The restored tabs' icons started a network session at launch") { t in
            let store = FaviconStore()
            for index in 0..<20 { _ = store.cachedIcon(for: URL(string: "https://i\(index).kite-regression.example/")) }
            @MainActor func session(_ value: Any) -> Bool {
                let mirror = Mirror(reflecting: value)
                if mirror.displayStyle == .optional { return mirror.children.first.map { session($0.value) } ?? false }
                return value is URLSession
            }
            let stored = Mirror(reflecting: store).children
            t.check(stored.contains { $0.label?.contains("session") == true }, "the store has a session")
            t.check(!stored.contains { session($0.value) }, "looking up icons that aren't there doesn't make it")
        },

        RegressionCase("b1f3f0db bookmarks-prefetched", "Many bookmarks slowed the launch", engine: .webkit, timeout: 30) { t in
            let data = t.folder(), support = data.appendingPathComponent("Support"), url = support.appendingPathComponent("Bookmarks.plist")
            try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            let root = BookmarkStore.Root(bar: .init(title: "Bookmarks Bar", url: nil, children: []), other: .init(title: "Other Bookmarks", url: nil, children: []))
            guard (try? PropertyListEncoder().encode(root).write(to: url)) != nil else { t.check(false, "a bookmarks file"); return }
            // Last read long ago.
            var times = [timespec(tv_sec: 1_000_000_000, tv_nsec: 0), timespec(tv_sec: 0, tv_nsec: Int(UTIME_NOW))]
            utimensat(AT_FDCWD, url.path, &times, 0)
            @MainActor func readAt() -> Int { var info = stat(); return stat(url.path, &info) == 0 ? info.st_atimespec.tv_sec : 0 }
            guard t.check(readAt() == 1_000_000_000, "not read yet", "\(readAt())") else { return }
            // The main thread stands still in `main`: another one reads them.
            let read = await t.pausedLaunch(data) { _ in await t.until(10) { readAt() != 1_000_000_000 } }
            t.check(read == true, "the bookmarks are read while AppKit starts")
        },

        RegressionCase("862ee058 host-search-indexed", "Address suggestions were slow with a large history", timeout: 60) { t in
            let file = t.folder().appendingPathComponent("History.sqlite"), now = Date().timeIntervalSince1970
            let filled = await background {
                HistoryWriter(file: file).write((0..<40_000).map {
                    .init(url: "https://site\($0).kite-regression.example/some/longer/path/\($0)?q=\($0)", title: "A page with a title, number \($0)", count: 1, last: now - Double($0))
                })
            }
            t.equal(filled, 40_000, "a history of 40,000 pages")
            let store = HistoryStore(file: file)
            @MainActor func search(_ text: String) async -> Int {
                await withCheckedContinuation { done in store.search(text, limit: 6) { done.resume(returning: $0.count) } }
            }
            // SQLite counts the rows a statement went through without an index.
            @MainActor func scanned(_ name: String) -> Int32 {
                guard let statement = t.stored(store, name) as? OpaquePointer else { return -1 }
                return sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_FULLSCAN_STEP, 1)
            }
            // Eleven hosts start with it: the index alone answers.
            t.equal(await search("site1234"), 6, "a site's name is found")
            t.check(scanned("hostSearch") == 0 && scanned("search") == 0, "without going through the pages")
            t.equal(await search("no such page"), 0, "a text no page has")
            t.check(scanned("search") >= 39_000, "is looked for in all of them")
        },

        RegressionCase("f5e3fc4c import-in-steps", "A large history import blocked all other work with the history", timeout: 30) { t in
            let file = t.folder().appendingPathComponent("History.sqlite"), now = Date().timeIntervalSince1970
            let writer = UncheckedBox(HistoryWriter(file: file))   // the tables
            let visits = (0..<8000).map { BrowserImport.Visit(url: "https://v\($0).kite-regression.example/", title: "V", count: 1, last: now) }
            // Another connection, asking after each commit how far it is.
            let commits = PerfCount(), steps = UncheckedBox(PerfSteps(file: file))
            t.check(steps.value.count() == 0, "an empty history")
            let done = PerfCount()
            DispatchQueue.global(qos: .userInitiated).async { commits.add(writer.value.write(visits)); done.add() }
            let seen = await background { () -> Set<Int> in
                var seen: Set<Int> = []
                while done.value == 0 { seen.insert(steps.value.count()) }
                return seen
            }
            t.check(commits.value == 8000 && steps.value.count() == 8000, "all written")
            let between = seen.filter { $0 > 0 && $0 < 8000 }
            t.check(!between.isEmpty && between.allSatisfy { $0 % 1000 == 0 }, "in steps of 1,000, others getting their turn in between", "\(seen.sorted())")
        },

        RegressionCase("c2446b9a import-dates-bounded", "Damaged dates in another browser's history could crash Kite") { t in
            let file = t.folder().appendingPathComponent("History.sqlite"), now = Date().timeIntervalSince1970
            let dates = [Double(Int64.max) / 1e6 - 11_644_473_600, Double(Int64.min) / 1e6, .infinity, -1, now - 60]
            _ = HistoryWriter(file: file).write(dates.enumerated().map { .init(url: "https://d\($0).kite-regression.example/", title: "D", count: .max, last: $1) })
            let entries = await withCheckedContinuation { done in HistoryStore(file: file).list(query: "", limit: 10, offset: 0) { done.resume(returning: $0) } }
            t.equal(entries.count, dates.count, "every page is there")
            let bad = entries.filter { !(0...(now + 5)).contains($0.lastVisit.timeIntervalSince1970) }
            guard t.check(bad.isEmpty, "no visit before 1970 or after today", "\(bad.map(\.lastVisit.timeIntervalSince1970))") else { return }
            t.check(entries.allSatisfy { _ = Int64($0.lastVisit.timeIntervalSince1970 * 1000); return $0.visits > 0 }, "their dates can be shown")
        },

        RegressionCase("63761a26 logins-sorted-once", "Loading a few thousand saved logins stalled the main thread", timeout: 60) { t in
            let store = PasswordStore.shared
            guard t.check(store.isMemory, "logins in memory only") else { return }
            let logins = (0..<3000).map { Login(origin: SiteOrigin(url: URL(string: "https://www.l\(($0 * 7919) % 3000).kite-regression.co.uk/")!)!, username: "u\($0)") }
            t.afterwards { store.applySynced(saving: [], deleting: logins) { _ in } }
            let once = PerfClock.mainCPU { for login in logins { _ = login.origin.site } }
            var saved = false
            let spent = await PerfClock.mainCPU {
                store.save(logins.map { ($0, "x") }) { _ in saved = true }
                _ = await t.until(40) { saved }
            }
            t.check(saved && store.logins.count >= 3000, "3,000 logins", "\(store.logins.count)")
            t.check(spent < once * 8 + 60, "each login's site is looked up once, not in every comparison", String(format: "%.0f ms, one lookup each %.0f ms", spent, once))
        },

        RegressionCase("58d6e46e cookies-hashed-elsewhere", "Login sync converted and hashed every cookie on the main thread at each look") { t in
            let cookies = (0..<400).compactMap { HTTPCookie(properties: [.name: "c", .value: "v\($0)", .domain: "c\($0).kite-regression.example", .path: "/", .secure: "TRUE"]) }
            let (main, other) = t.countCookieReads()
            let engine = LoginSyncEngine(transport: PerfTransport(), local: PerfJar(cookies), stateURL: nil, options: .init { $0 })
            await engine.flush()
            t.check(other.value >= cookies.count, "every cookie is looked at", "\(other.value)")
            t.equal(main.value, 0, "cookies looked at on the main thread")
        },

        RegressionCase("bad7c79a push-one-zone", "Every iCloud push fetched all sync zones") { t in
            let sync = PasswordSync.shared, transport = PerfTransport()
            guard t.check(sync.engine == nil, "no password sync in tests") else { return }
            let engine = PasswordSyncEngine(transport: transport, local: PerfLogins(), stateURL: nil)
            await engine.start()
            guard t.store(Optional(engine), in: sync, "engine") else { return }
            t.afterwards { engine.stop(); t.store(PasswordSyncEngine?.none, in: sync, "engine") }
            @MainActor func push(_ zone: String) async -> Int {
                let before = transport.fetches
                LoginSync.shared.didReceiveRemoteNotification(["aps": ["content-available": 1], "ck": [
                    "ce": 2, "cid": CloudKitTransport.containerID, "nid": UUID().uuidString,
                    "fet": ["dbs": 1, "zid": zone, "zoid": "_defaultOwner_", "sid": "changes-" + zone]]])
                await t.sleep(0.2)
                return transport.fetches - before
            }
            t.equal(await push(PasswordSync.zoneName), 1, "a push for the passwords' zone fetches it")
            t.equal(await push(LoginSync.zoneName), 0, "fetches of the passwords' zone for a push of another")
        },
    ]

    static func background<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: body()) } }
    }
}

extension RegressionTest {
    /// Counts looks at cookies' values, on the main thread and on others.
    func countCookieReads() -> (main: PerfCount, other: PerfCount) {
        let main = PerfCount(), other = PerfCount()
        replace(HTTPCookie.self, "value") { old in
            typealias Getter = @convention(c) (AnyObject, Selector) -> NSString
            let call = unsafeBitCast(old, to: Getter.self)
            return { cookie in
                (Thread.isMainThread ? main : other).add()
                return call(cookie, NSSelectorFromString("value"))
            } as @convention(block) (AnyObject) -> NSString
        }
        return (main, other)
    }
}

/// iCloud, empty; counts fetches.
private final class PerfTransport: LoginSyncTransport {
    weak var delegate: LoginSyncTransportDelegate?
    var fetches = 0
    func start() async {}
    func stop() {}
    func fetchChanges() async -> Bool { fetches += 1; return true }
    func refetch(sites: Set<String>) async -> Bool { true }
    func invalidate(sites: Set<String>) {}
    func markChanged(_ sites: Set<String>) {}
    func sendChanges() async {}
    func delete(site: String) {}
    func deleteAll() async throws {}
    func reset() {}
}

private final class PerfJar: LoginSyncLocalStore {
    var onCookiesChanged: (() -> Void)?
    let cookies: [HTTPCookie]
    init(_ cookies: [HTTPCookie]) { self.cookies = cookies }
    func allCookies() async -> [HTTPCookie] { cookies }
    func setCookies(_ cookies: [HTTPCookie]) async {}
    func deleteCookies(_ cookies: [HTTPCookie]) async {}
    func readStorage(origin: String) async -> [String: String]? { nil }
    func writeStorage(origin: String, set: [String: String], remove: [String]) async -> Bool { true }
}

private final class PerfLogins: PasswordSyncLocalStore {
    func savedLogins() async -> [SavedLogin]? { [] }
    func passwords(for logins: [SavedLogin]) async -> [String: String] { [:] }
    func apply(saving: [PortableLogin], deleting: [SavedLogin]) async -> Set<String> { [] }
    var neverSaveOrigins: [String] { [] }
    func setNeverSave(_ origin: String, _ never: Bool) {}
}

/// How many pages a history has, through a connection of its own.
private final class PerfSteps {
    private var db: OpaquePointer?
    init(file: URL) { sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil); sqlite3_busy_timeout(db, 1000) }
    deinit { sqlite3_close(db) }
    func count() -> Int {
        var statement: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM visits", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : -1
    }
}
#endif
