#if DEBUG
import AppKit
import WebKit

/// Regression tests: settings, stored values, tab search's texts, the task manager, uploads and updates.
extension TabsRegression {
    static let settings: [RegressionCase] = [
        RegressionCase("05fdb57f search-text", "A tab whose title changed was no longer found by its page's text") { t in
            let port = await t.pages("<!doctype html><title>One</title><meta name=description content='Where walruses rest on the ice'><h1>Habitat</h1>")
            let window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window) else { return }
            guard t.check(await t.until(4) { tab.searchDescription?.contains("walruses") == true }, "the page's text is noted") else { return }
            _ = await t.js(tab, "document.title = '(1) One'")
            guard t.check(await t.until(3) { tab.title == "(1) One" }, "the title changes") else { return }
            t.check(tab.searchDescription?.contains("walruses") == true, "its text is still there", tab.searchDescription ?? "none")
        },
        RegressionCase("24b9ee21 own-defaults", "Test runs changed the user's real settings") { t in
            let key = "kiteRegression-\(UUID().uuidString)"
            UserDefaults.standard.set("test", forKey: key)
            t.afterwards { UserDefaults.standard.removeObject(forKey: key) }
            guard let app = Bundle.main.bundleIdentifier, let folder = AppPaths.overrideFolder else { t.check(false, "a run with its own folder"); return }
            CFPreferencesAppSynchronize(app as CFString)
            t.check(CFPreferencesCopyAppValue(key as CFString, app as CFString) == nil, "the app's own settings don't have it")
            let file = folder.appendingPathComponent("defaults.plist")
            UserDefaults.standard.synchronize()
            t.check(await t.until(4) { NSDictionary(contentsOf: file)?[key] as? String == "test" }, "the run's folder does")
        },
        RegressionCase("af346589 removed-setting", "A stored setting for the removed vertical tabs could still change the layout", engine: .webkit, timeout: 60) { t in
            // Another Kite is launched on settings an older version left.
            let folder = t.folder(), file = folder.appendingPathComponent("defaults.plist")
            let old: [String: Any] = ["braveVerticalTabs": true, "braveVerticalTabsCollapsed": true, "safariCompactTabs": true, "arcSidebarWidth": 301.0]
            (old as NSDictionary).write(to: file, atomically: true)
            func stored() -> [String: Any] { NSDictionary(contentsOf: file) as? [String: Any] ?? [:] }
            guard let kite = t.launchKite(in: folder, log: t.folder().appendingPathComponent("log")) else { return }
            t.check(await t.until(30) { FileManager.default.fileExists(atPath: folder.appendingPathComponent("Support/.kite-pid").path) }, "it is up")
            await t.sleep(1)
            kite.terminate()
            t.check(await t.until(15) { !kite.isRunning }, "it quits")
            t.check(await t.until(5) { stored()["arcSidebarWidth"] as? Double == 301 && !stored().keys.contains { $0.hasPrefix("braveVertical") || $0 == "safariCompactTabs" } },
                    "the removed settings are gone, another one stays", "\(stored().keys.filter { old.keys.contains($0) }.sorted())")
        },
        RegressionCase("b5d84686 clear-hours", "Clearing browsing data for a huge number of hours crashed Kite") { t in
            for hours in [1e300, Double.infinity, .nan, -5] {
                let answered = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                    _ = FeatureBridge.handle("browsingData.clear", ["hours": hours], controller: nil, webView: nil) { _, error in done.resume(returning: error == nil) }
                }
                t.check(answered, "\(hours) hours")
            }
        },
        RegressionCase("61a85a81 clear-downloads-range", "Clear browsing data removed every download whatever the time range, and answered before the history was gone") { t in
            @MainActor func download(hoursAgo: Double) -> DownloadManager.Item {
                let item = DownloadManager.Item(download: nil, isPrivate: false, agentVisible: false)
                item.finished = true
                t.write(Date().addingTimeInterval(-hoursAgo * 3600).timeIntervalSinceReferenceDate, to: "started", of: item)
                t.check(abs(item.started.timeIntervalSinceNow + hoursAgo * 3600) < 5, "a download of \(hoursAgo) h ago")
                DownloadManager.shared.insertForTesting(item)
                t.afterwards { DownloadManager.shared.remove(item) }
                return item
            }
            let old = download(hoursAgo: 2), new = download(hoursAgo: 0)
            let marker = UUID().uuidString
            HistoryStore.shared.recordVisit(url: URL(string: "https://history.invalid/\(marker)")!, title: marker)
            let kept: Bool = await withCheckedContinuation { done in
                _ = FeatureBridge.handle("browsingData.clear", ["hours": 1, "downloads": true, "history": true], controller: nil, webView: nil) { _, _ in
                    let files = ["History.sqlite", "History.sqlite-wal"].map { AppPaths.support.appendingPathComponent($0) }
                    done.resume(returning: files.contains { (try? Data(contentsOf: $0))?.range(of: Data(marker.utf8)) != nil })
                }
            }
            t.check(!kept, "the history is gone when the answer comes")
            let items = DownloadManager.shared.items
            t.check(items.contains { $0 === old }, "a download from two hours ago stays")
            t.check(!items.contains { $0 === new }, "one from this hour goes")
        },
        RegressionCase("c2446b9a dialog-enter", "Enter in a settings dialog pressed Cancel") { t in
            let window = t.window()
            guard let tab = await t.tab("kite://settings", in: window), let page = tab.webView else { return }
            for _ in 0..<100 { if await t.js(tab, "typeof showDialog") as? String == "function" { break }; await t.sleep(0.05) }
            _ = await t.js(tab, "window.answer = 'open'; showDialog({ title: 'Test', body: h('input', { id: 'regressionField' }) }).then(ok => { window.answer = String(ok) }); document.querySelector('#regressionField').focus(); 0")
            window.window?.makeFirstResponder(page)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.window?.windowNumber ?? 0, context: nil, characters: "\r",
                                                   charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) else { continue }
                if type == .keyDown { page.keyDown(with: event) } else { page.keyUp(with: event) }
            }
            var answer = "open"
            for _ in 0..<60 where answer == "open" { await t.sleep(0.05); answer = await t.js(tab, "window.answer") as? String ?? "no page" }
            t.equal(answer, "true", "Enter answers with the dialog's button")
        },
        RegressionCase("c3f45a2c blocker-switches", "Switches that need the ad blocker looked on but did nothing without it") { t in
            let blocking = Preferences.shared.adBlocking
            t.afterwards { Preferences.shared.adBlocking = blocking }
            t.setDefault("blockCookieBanners", true)
            t.setDefault("blockCloakedTrackers", true)
            t.setDefault("stripTrackingParameters", true)
            let window = t.window()
            /// Each switch as the page shows it: on, usable, and the visible line under its name.
            @MainActor func shown() async -> String? {
                guard let tab = await t.tab("kite://settings#shields", in: window) else { return nil }
                defer { window.model.close(tab) }
                let script = """
                document.querySelector('#engines')?.options.length ? ['blockCookieBanners', 'blockCloakedTrackers', 'stripTrackingParameters'].map(key => {
                  const box = document.querySelector(`[data-key=${key}]`), desc = box.closest('.row').querySelector('.desc');
                  const text = desc ? [...desc.children].filter(e => getComputedStyle(e).visibility !== 'hidden').map(e => e.textContent).join('') : '';
                  return [box.checked, !box.disabled, /Turn on .Block trackers and ads/.test(text)].join();
                }).join(' ') : ''
                """
                for _ in 0..<100 { if let text = await t.js(tab, script) as? String, !text.isEmpty { return text }; await t.sleep(0.05) }
                return nil
            }
            Preferences.shared.adBlocking = false
            t.equal(await shown(), "false,false,true false,false,true true,true,false", "ad blocking off: banners and disguised trackers are off, locked and explained; links still work")
            Preferences.shared.adBlocking = true
            t.equal(await shown(), "true,true,false true,true,false true,true,false", "ad blocking on: the user's own choice again")
        },
        RegressionCase("e9393900 history-limits", "An absurd history limit crashed Kite") { t in
            let marker = "regression\(UUID().uuidString.prefix(8))"
            let url = URL(string: "https://\(marker).invalid/")!
            HistoryStore.shared.recordVisit(url: url, title: marker)
            t.afterwards { HistoryStore.shared.delete(url: url.absoluteString) }
            @MainActor func list(_ limit: Int, _ offset: Int) async -> Int {
                await withCheckedContinuation { done in HistoryStore.shared.list(query: marker, limit: limit, offset: offset) { done.resume(returning: $0.count) } }
            }
            t.equal(await list(.max, 0), 1, "a limit past any number of pages")
            t.equal(await list(.max, .max), 0, "an offset past the end")
            t.equal(await list(10, .min), 1, "a negative offset")
            let found = await withCheckedContinuation { done in HistoryStore.shared.search(marker, limit: .max) { done.resume(returning: $0.count) } }
            t.equal(found, 1, "a search with that limit")
        },
        RegressionCase("b5d84686 task-order", "The task manager shuffled rows with equal values, or crashed, when sorted downwards", engine: .webkit) { t in
            let port = await t.pages("<title>p</title>")
            let window = t.window()
            for name in ["a", "b", "c", "d"] { guard await t.tab("http://127.0.0.1:\(port)/\(name)", in: window) != nil else { return } }
            let manager = TaskManager.shared
            NSApp.windows.first { $0.title == "Task Manager" }?.close()   // forgets earlier readings
            manager.show()
            guard let panel = NSApp.windows.first(where: { $0.title == "Task Manager" }), let table = t.views(NSTableView.self, in: panel.contentView).first else {
                t.check(false, "the task manager"); return
            }
            let descriptors = table.sortDescriptors
            t.afterwards { table.sortDescriptors = descriptors; panel.close() }
            @MainActor func column(_ id: String) -> [String] {
                guard let column = table.tableColumns.first(where: { $0.identifier.rawValue == id }) else { return [] }
                return (0..<manager.numberOfRows(in: table)).map { (manager.tableView(table, viewFor: column, row: $0) as? NSTextField)?.stringValue ?? "" }
            }
            // Until its second reading every page's CPU share is 0: equal rows (Kite's own row always comes first).
            let before = column("pid")
            guard t.check(before.count >= 5 && Set(column("cpu").dropFirst()).count == 1, "rows with the same CPU share", "\(column("cpu"))") else { return }
            for ascending in [false, true] {
                table.sortDescriptors = [NSSortDescriptor(key: "cpu", ascending: ascending)]
                t.equal(column("pid"), before, "sorted \(ascending ? "up" : "down"), equal rows keep their order")
            }
        },
    ]
}
#endif
