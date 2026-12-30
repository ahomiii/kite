#if DEBUG
import AppKit
import SQLite3
import WebKit

/// MediaDataRegression: the session, bookmarks, history, profiles and other files Kite keeps.
@MainActor
enum MediaSessionCases {
    private static let fm = FileManager.default
    private static var support: URL { AppPaths.support }
    private static var bookmarks: URL { support.appendingPathComponent("Bookmarks.plist") }
    private static var readingList: URL { support.appendingPathComponent("ReadingList.plist") }

    /// The case has these files of the profile for itself: put back as they were afterwards.
    private static func borrow(_ t: RegressionTest, _ files: [URL]) {
        BookmarkStore.shared.flushSync()
        ReadingList.shared.flushSync()
        let before: [(URL, Data?)] = files.map { ($0, try? Data(contentsOf: $0)) }
        for file in files { try? fm.removeItem(at: file) }
        t.afterwards {
            for (file, data) in before {
                for url in asides(file) { try? fm.removeItem(at: url) }
                if let data { try? data.write(to: file) } else { try? fm.removeItem(at: file) }
            }
        }
    }

    private static func asides(_ file: URL) -> [URL] {
        let name = file.deletingPathExtension().lastPathComponent + " (unreadable"
        return ((try? fm.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []).filter { $0.lastPathComponent.hasPrefix(name) }
    }

    private static func savedBookmarks() -> BookmarkStore.Root? {
        (try? Data(contentsOf: bookmarks)).flatMap { try? PropertyListDecoder().decode(BookmarkStore.Root.self, from: $0) }
    }

    private static func savedReadingList() -> [ReadingList.Item]? {
        (try? Data(contentsOf: readingList)).flatMap { try? PropertyListDecoder().decode([ReadingList.Item].self, from: $0) }
    }

    static func borrowSession(_ t: RegressionTest) {
        borrow(t, [SessionStore.fileURL, SessionStore.legacyURL, SessionStore.lastSessionURL, SessionStore.legacyLastSessionURL])
    }

    static func session(_ address: String, tabs count: Int = 1) -> [WindowRecord] {
        let tabs = (0..<count).map { _ in
            TabRecord(id: UUID(), kind: .normal, url: URL(string: address), homeURL: nil, title: "Tab", state: nil,
                      lastActive: Date(timeIntervalSinceReferenceDate: 800_000_000))
        }
        let space = SpaceRecord(id: UUID(), name: "Space", icon: "", theme: .default, pinned: [], tabs: tabs, selected: tabs[0].id)
        return [WindowRecord(favorites: [], spaces: [space], currentSpace: 0, frame: nil)]
    }

    static func save(_ windows: [WindowRecord], in given: SessionStore? = nil, sync: Bool = true) {
        let store = given ?? SessionStore()
        store.windowsProvider = { windows }
        store.saveNow(sync: sync)
    }

    private static func addresses(_ session: SessionRecord?) -> [String] {
        session?.windows.flatMap(\.allTabs).compactMap { $0.url?.absoluteString } ?? []
    }

    /// Closes the only window of the user's (beside an agent's hidden one, if asked) and reads the saved session.
    private static func closeLastWindow(_ t: RegressionTest, besideAgent: Bool) async {
        borrowSession(t)
        let port = await t.pages("<!doctype html><title>kept</title>"), url = "http://127.0.0.1:\(port)/kept"
        let window = t.window()
        guard await t.tab(url, in: window, timeout: 40) != nil else { return }
        for other in t.app.windows where other !== window { other.window?.close() }
        t.afterwards { if t.app.windows.allSatisfy({ $0.model.isPrivate || $0 === window }) { t.app.newWindow(nil) } }
        if besideAgent {
            let agent = t.app.openWindow(model: BrowserModel(isPrivate: false), hidden: true)
            t.afterwards { agent.window?.close() }
        }
        SessionStore.shared.windowsProvider = { t.app.sessionWindows }
        t.afterwards { SessionStore.shared.windowsProvider = nil }
        t.check(SessionStore.read(SessionStore.fileURL) == nil, "nothing is saved yet")
        window.window?.close()
        t.equal(addresses(SessionStore.read(SessionStore.fileURL)), [url], "the saved session has the closed window's tab")
    }

    private static func rows(_ store: HistoryStore) async -> [String: Int] {
        let list = await withCheckedContinuation { c in store.list(query: "", limit: 100, offset: 0) { c.resume(returning: $0) } }
        return Dictionary(list.map { ($0.url.absoluteString, $0.visits) }, uniquingKeysWith: +)
    }

    static let cases: [RegressionCase] = MediaDataRegression.patient([
        // MARK: Session

        RegressionCase("e9393900 last-window-tabs", "Closing the last window lost its tabs for the next launch") { t in
            await closeLastWindow(t, besideAgent: false)
        },

        RegressionCase("fd416d6e last-window-beside-agent", "Closing the last window while an agent's hidden window was open lost its tabs") { t in
            await closeLastWindow(t, besideAgent: true)
        },

        RegressionCase("8f0bf5d2 failed-session-copy", "A copy that failed at launch deleted the previous session's backup") { t in
            borrowSession(t)
            save(session("https://old.example/"))
            SessionStore().preserveLastSession()
            t.equal(addresses(SessionStore().loadLastSession()), ["https://old.example/"], "the backup before")
            save(session("https://new.example/"))
            // No new file can be made in the folder; files in it can still be deleted.
            @MainActor func chmod(_ arguments: [String]) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/chmod")
                process.arguments = arguments + [support.path]
                if (try? process.run()) != nil { process.waitUntilExit() }
            }
            chmod(["+a", "everyone deny add_file"])
            let blocked = (try? Data().write(to: support.appendingPathComponent("regression-probe"))) == nil
            SessionStore().preserveLastSession()
            chmod(["-N"])
            t.check(blocked, "the copy can't be made")
            t.equal(addresses(SessionStore().loadLastSession()), ["https://old.example/"], "the backup is still there")
        },

        RegressionCase("bc3ccb75 far-off-date", "Kite crashed at launch when the session file's date was centuries away") { t in
            borrowSession(t)
            save(session("https://dated.example/"))
            // The disk keeps dates as 64 bits of nanoseconds and cuts this one to the earliest there is, which has
            // no nanoseconds once its seconds and fraction are taken apart and put together again.
            var times = [timespec(tv_sec: -9_400_000_000, tv_nsec: 0), timespec(tv_sec: -9_400_000_000, tv_nsec: 0)]
            t.check(utimensat(AT_FDCWD, SessionStore.fileURL.path, &times, 0) == 0, "the date is set")
            var info = stat()
            t.check(stat(SessionStore.fileURL.path, &info) == 0 && info.st_mtimespec.tv_sec < -9_223_372_036, "the date is too far for nanoseconds", "\(info.st_mtimespec.tv_sec)")
            SessionStore.prefetch()
            let next = SessionStore()
            next.preserveLastSession()
            t.equal(addresses(next.load()), ["https://dated.example/"], "the session loads")
        },

        RegressionCase("b5d84686 save-order", "Saves could finish out of order, leaving an older session, bookmarks, reading list or permissions", engine: .webkit) { t in
            let sites = support.appendingPathComponent("SitePermissions.plist")
            borrowSession(t)
            borrow(t, [bookmarks, readingList, sites])
            // Each store writes something large, which takes a while, and at once something small.
            let large = String(repeating: "x", count: 12_000_000)
            let sessions = SessionStore()
            save(session("https://first.example/", tabs: 5000), in: sessions, sync: false)
            save(session("https://last.example/"), in: sessions)

            let permissions = SitePermissions.reloadedForTesting()
            permissions.set(.block, .camera, for: "https://" + large)
            permissions.set(nil, .camera, for: "https://" + large)
            permissions.set(.block, .camera, for: "https://last.example")
            permissions.flushForTesting()

            let store = BookmarkStore.shared, list = ReadingList.reloadedForTesting()
            t.afterwards { store.remove(url: URL(string: "https://last.example/")!); store.flushSync() }
            store.add(url: URL(string: "https://first.example/")!, title: large, to: store.other)
            list.add(url: URL(string: "https://first.example/")!, title: large)
            // Their delayed saves start after a second; the quit right behind them.
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    MainActor.assumeIsolated {
                        store.remove(url: URL(string: "https://first.example/")!)
                        store.add(url: URL(string: "https://last.example/")!, title: "Last", to: store.other)
                        if let id = list.items.first?.id { list.remove(id) }
                        list.add(url: URL(string: "https://last.example/")!, title: "Last")
                        store.flushSync()
                        list.flushSync()
                        t.equal(savedBookmarks()?.other.children?.last?.url?.host ?? "none", "last.example", "bookmarks right after quitting's save")
                        done.resume()
                    }
                }
            }
            await t.sleep(1)
            t.equal(Set(addresses(SessionStore.read(SessionStore.fileURL))), ["https://last.example/"], "session")
            let kept = (try? Data(contentsOf: sites)).flatMap { try? PropertyListDecoder().decode([String: [String: String]].self, from: $0) }
            t.check(kept.map { Array($0.keys) } == ["https://last.example"], "site permissions", "\(kept?.keys.map { $0.prefix(30) } ?? [])")
            t.equal(savedBookmarks()?.other.children?.suffix(1).map { String($0.title.prefix(10)) } ?? [], ["Last"], "bookmarks")
            t.equal(savedReadingList()?.map { String($0.title.prefix(10)) } ?? [], ["Last"], "reading list")
        },

        // MARK: Bookmarks and reading list

        RegressionCase("b28621a5 damaged-bookmarks", "A damaged bookmarks file was overwritten with an empty one, losing every bookmark", engine: .webkit) { t in
            let folder = t.folder(), file = folder.appendingPathComponent("Support/Bookmarks.plist")
            let damaged = Data("not a property list".utf8)
            try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? damaged.write(to: file)
            guard MediaDataRegression.launch(t, folder: folder) != nil else { return }
            t.check(await t.until(30) { !asides(file).isEmpty }, "the next launch moves the damaged file aside")
            t.check(asides(file).first.flatMap { try? Data(contentsOf: $0) } == damaged, "as it was")
        },

        RegressionCase("b5d84686 edits-before-quit", "Bookmark and reading-list edits in the last second before quitting were lost") { t in
            let page = URL(string: "https://just-before-quit.example/")!
            BookmarkStore.shared.flushSync()
            ReadingList.shared.flushSync()
            BookmarkStore.shared.add(url: page, title: "Quit")
            ReadingList.shared.add(url: page, title: "Quit")
            t.afterwards {
                BookmarkStore.shared.remove(url: page)
                if let id = ReadingList.shared.items.first(where: { $0.url == page })?.id { ReadingList.shared.remove(id) }
            }
            // What ⌘Q asks the app (a delegate of its own: this run goes on).
            _ = AppDelegate().applicationShouldTerminate(NSApp)
            t.check(savedBookmarks()?.bar.children?.contains { $0.url == page } == true, "the bookmark is on disk")
            t.check(savedReadingList()?.contains { $0.url == page } == true, "the reading-list page is on disk")
        },

        RegressionCase("b5d84686 folder-into-itself", "Dragging a bookmark folder into its own subfolder lost the folder") { t in
            let store = BookmarkStore.shared, before = store.bar.children?.count ?? 0
            store.addFolder(title: "Outer")
            guard let outer = store.bar.children?.last else { t.check(false, "a folder"); return }
            store.addFolder(title: "Inner", to: outer)
            t.afterwards { store.remove(outer) }
            guard let inner = outer.children?.first else { t.check(false, "a subfolder"); return }
            store.add(url: URL(string: "https://inside.example/")!, title: "Inside", to: inner)
            let actions = UndoCenter.shared.seq
            store.move(outer, to: inner, index: 0)
            store.move(outer, to: outer, index: 0)
            t.check(store.bar.children?.count == before + 1 && store.bar.children?.last === outer && outer.children?.count == 1 && outer.children?.first === inner
                    && inner.children?.map(\.title) == ["Inside"], "the folders stay as they were")
            t.equal(UndoCenter.shared.seq, actions, "nothing to undo")
        },

        // MARK: History

        RegressionCase("bbf2ccc2 history-fragments", "The same page appeared many times in history, once per #fragment") { t in
            let store = HistoryStore(file: t.folder().appendingPathComponent("History.sqlite"))
            for fragment in ["", "#a", "#b"] { store.recordVisit(url: URL(string: "https://page.example/p" + fragment)!, title: "P") }
            let all = await rows(store)
            t.equal(all, ["https://page.example/p": 3], "one row, with every visit")
        },

        RegressionCase("f5e3fc4c history-locked", "A visit was lost while another connection held the history database") { t in
            let file = t.folder().appendingPathComponent("History.sqlite")
            let store = HistoryStore(file: file)
            store.recordVisit(url: URL(string: "https://before.example/")!, title: "")
            _ = await rows(store)
            store.flushSync()   // the new database's clean-up is over
            let locked: Bool = await withCheckedContinuation { done in
                DispatchQueue.global().async {
                    var other: OpaquePointer?
                    sqlite3_open(file.path, &other)
                    sqlite3_busy_timeout(other, 1000)
                    done.resume(returning: sqlite3_exec(other, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK)
                    Thread.sleep(forTimeInterval: 0.5)
                    sqlite3_exec(other, "COMMIT", nil, nil, nil)
                    sqlite3_close(other)
                }
            }
            t.check(locked, "the database is held")
            store.recordVisit(url: URL(string: "https://meanwhile.example/")!, title: "")
            let all = await rows(store)
            t.equal(all["https://meanwhile.example/"], 1, "the visit made meanwhile is there")
        },

        // MARK: Profiles

        RegressionCase("6d1d1d77 unreadable-profiles", "An unreadable profile list was replaced by an empty one") { t in
            let file = ProfileContext.registryRoot.appendingPathComponent("Profiles.plist")
            borrow(t, [file])
            let damaged = Data("not a property list".utf8)
            try? damaged.write(to: file)
            t.check((try? Profiles.create(name: "Regression")) == nil, "making a profile fails")
            t.check((try? Data(contentsOf: file)) == damaged, "the list is as it was")
        },

        RegressionCase("30781a96 own-data-folder", "A run with its own data folder forgot cookies and sign-ins at every launch") { t in
            let id = Profiles.overrideStoreID(URL(fileURLWithPath: "/tmp/kite-a"))
            // The same at every launch of every build: a store under another name would be a new, empty one.
            t.equal(id, Profiles.overrideStoreID(URL(fileURLWithPath: "/tmp/kite-a/")), "the folder's store keeps its name")
            t.equal(id.uuidString, "F15CDF8A-1F2A-5378-BBEB-E4948D7DB6E8", "…from launch to launch")
            t.check(id != Profiles.overrideStoreID(URL(fileURLWithPath: "/tmp/kite-b")), "another folder has another store")
        },

        RegressionCase("b5d84686 stored-profile", "A stored setting could make Kite open in another profile") { t in
            t.setDefault("KiteProfile", UUID().uuidString)
            t.check(UserDefaults.standard.string(forKey: "KiteProfile") != nil, "a profile is stored")
            t.check(LaunchArguments.string("KiteProfile") == nil, "only launch arguments name the profile")
        },

        RegressionCase("f5e3fc4c second-launch", "Opening the same profile twice ran two Kites on the same data", engine: .webkit) { t in
            guard let folder = AppPaths.overrideFolder, let second = MediaDataRegression.launch(t, folder: folder) else { t.check(false, "a run with its own folder"); return }
            t.check(await t.until(30) { !second.isRunning } && second.terminationStatus == 0, "the second one hands over and quits")
        },
    ])
}
#endif
