#if DEBUG
import AppKit
import WebKit

/// Regression tests: tabs put to sleep, waking them, and pages of a split whose process ends.
extension TabsRegression {
    static let sleeping: [RegressionCase] = [
        RegressionCase("a379426c old-tabs-stay", "Switching to Vertical or restoring a session put away every tab last viewed long ago") { t in
            let model = BrowserModel(isPrivate: false)
            guard let (window, tab) = await idleTab(model, t) else { return }
            let past = Date().addingTimeInterval(-3 * 86400)
            @MainActor func sleeps(opened: Date, layoutSince: Date) -> Bool {
                (tab.lastActive, tab.openedAt, Preferences.shared.interfaceSince) = (past, opened, layoutSince)
                window.unloadIdleTabsIfNeeded(force: true)
                return !tab.isLive
            }
            t.check(!sleeps(opened: Date(), layoutSince: past), "a tab restored a moment ago stays loaded")
            t.check(!sleeps(opened: past, layoutSince: Date()), "so does one from before the switch to this layout")
            t.check(sleeps(opened: past, layoutSince: past), "one unused all that time sleeps")
            t.check(model.contains(tab), "in its place")
        },
        RegressionCase("8f0bf5d2 activating-click", "The click that brought a window forward hit the wrong row, because idle tabs went away during it") { t in
            let model = BrowserModel(isPrivate: false)
            guard let (window, tab) = await idleTab(model, t) else { return }
            let past = Date().addingTimeInterval(-3 * 86400)
            (tab.lastActive, tab.openedAt, Preferences.shared.interfaceSince) = (past, past, past)
            window.lastUnloadCheck = .distantPast
            window.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window.window))
            t.check(tab.isLive && model.contains(tab), "nothing changes while the window comes forward")
            t.check(await t.until(2) { !tab.isLive }, "the idle tab sleeps right after")
        },
        RegressionCase("bc8e8bc9 mac-slept", "After a night with the Mac asleep every background tab had been put to sleep") { t in
            let window = t.window()
            let night = window.model.newTab(url: URL(string: "about:blank#night"), select: false)
            let idle = window.model.newTab(url: URL(string: "about:blank#idle"), select: false)
            window.model.newTab(url: URL(string: "about:blank#front"))
            for tab in [night, idle] { _ = tab.makeWebView() }
            guard t.check(await t.until { !night.isLoading && !idle.isLoading }, "the tabs load") else { return }
            for tab in [night, idle] { tab.lastActive = Date().addingTimeInterval(-8 * 3600) }
            // The clock that stops while the Mac sleeps went on for a minute only.
            t.write(Tab.awakeNow() - 60, to: "lastActiveAwake", of: night)
            TabLifecycle.shared.sweep(olderThan: 3 * 3600)
            t.check(night.isLive, "a tab used a minute before the Mac slept stays loaded")
            t.check(!idle.isLive, "one unused for 8 h with the Mac awake sleeps")
        },
        RegressionCase("6d1d1d77 form-result-stays", "A page that answers a form went to sleep, and the form was sent again on waking", engine: .webkit) { t in
            guard let (server, port) = await t.server({ path, _ in
                var response = SelfTestHTTPServer.Response()
                response.body = Data((path == "/form" ? "<!doctype html><form method=post action=/posted><input name=a value=b></form>" : "<!doctype html>done").utf8)
                return response
            }) else { return }
            let window = t.window()
            guard let form = await t.tab("http://127.0.0.1:\(port)/form", in: window) else { return }
            _ = await t.js(form, "document.forms[0].submit()")
            guard t.check(await t.until { form.committedURL?.path == "/posted" && form.webView?.isLoading == false }, "the form is sent") else { return }
            guard let plain = await t.tab("http://127.0.0.1:\(port)/plain", in: window),
                  await t.tab("http://127.0.0.1:\(port)/front", in: window) != nil else { return }
            for tab in [form, plain] { tab.lastActive = Date().addingTimeInterval(-10 * 3600) }
            TabLifecycle.shared.sweep(olderThan: 3600)
            t.check(form.isLive, "the form's answer stays loaded")
            t.check(!plain.isLive, "another page sleeps")
            t.equal(server.hits("/posted"), 1, "sent once")
        },
        RegressionCase("ba947315 selection-first", "Clicking a tab that wasn't loaded showed no reaction until its page was made") { t in
            t.afterwards { Bench.earlyFrame = nil }
            for layout in [Interface.brave, .arc] {
                t.use(layout)
                let window = t.window()
                let tabs = ["a", "b"].map { window.model.newTab(url: URL(string: "about:blank#\($0)"), select: false) }
                window.model.select(tabs[0])
                t.layout(window)
                @MainActor func shown(_ tab: Tab) -> Bool {
                    if let brave = window.chrome as? BraveChrome { return brave.strip.layers[tab.id]?.isActive == true }
                    return (window.chrome as? ArcChrome)?.sidebar.currentSpace?.row(for: tab)?.isCurrent == true
                }
                t.check(shown(tabs[0]) && !shown(tabs[1]) && !tabs[1].isLive, "\(layout.title): the first tab is lit")
                var frames: [(lit: Bool, live: Bool)] = []
                Bench.earlyFrame = { frames.append((shown(tabs[1]) && !shown(tabs[0]), tabs[1].isLive)) }
                window.model.select(tabs[1])
                t.check(frames.count == 1 && frames[0].lit && !frames[0].live, "\(layout.title): the clicked tab is lit before its page is made", "\(frames)")
                t.check(tabs[1].isLive, "\(layout.title): then the page is")
            }
        },
    ]

    /// A Vertical window with a loaded tab in the background.
    private static func idleTab(_ model: BrowserModel, _ t: RegressionTest) async -> (BrowserWindowController, Tab)? {
        let since = Preferences.shared.interfaceSince
        t.afterwards { Preferences.shared.interfaceSince = since }
        t.setDefault("sleepTabsAfterMinutes", 180)
        let tab = model.newTab(url: URL(string: "about:blank#idle"), select: false)
        model.newTab(url: URL(string: "about:blank#front"))
        guard let (window, _) = t.vertical(model) else { return nil }
        _ = tab.makeWebView()
        guard t.check(await t.until { !tab.isLoading }, "the tab loads") else { return nil }
        await t.sleep(0.05)   // the new window's own check is over
        return (window, tab)
    }

    static let splits: [RegressionCase] = [
        RegressionCase("f5e3fc4c crashed-pane", "A split pane whose page crashed stayed blank", engine: .webkit) { t in
            guard let (server, window, panes) = await split(t), let page = panes[0].webView, let pid = TaskManager.webProcessID(page) else { return }
            kill(pid, SIGKILL)
            t.check(await t.until(6) { server.hits("/left") == 2 && panes[0].webView?.isLoading == false }, "the pane loads its page again", "\(server.hits("/left")) loads")
            t.check(panes[0].webView === page && window.splits.visible?.tabs == panes, "in its split")
        },
        RegressionCase("f5e3fc4c end-process-pane", "The task manager's End process put a pane on screen to sleep", engine: .webkit) { t in
            guard let (server, window, panes) = await split(t), let page = panes[0].webView, let pid = TaskManager.webProcessID(page) else { return }
            let manager = TaskManager.shared
            manager.show()
            guard let panel = NSApp.windows.first(where: { $0.title == "Task Manager" }), let table = t.views(NSTableView.self, in: panel.contentView).first,
                  let column = table.tableColumns.first(where: { $0.identifier.rawValue == "pid" }) else { t.check(false, "the task manager"); return }
            t.afterwards { panel.close() }
            let row = (0..<manager.numberOfRows(in: table)).first { (manager.tableView(table, viewFor: column, row: $0) as? NSTextField)?.stringValue == String(pid) }
            guard let row else { t.check(false, "the pane's process is listed"); return }
            table.selectRowIndexes([row], byExtendingSelection: false)
            manager.endProcess()
            t.check(panes[0].webView === page, "the pane keeps its page view")
            t.check(await t.until(6) { server.hits("/left") == 2 && page.isLoading == false }, "its page loads again", "\(server.hits("/left")) loads")
            t.check(TaskManager.webProcessID(page) != pid, "in a new process")
            t.check(window.splits.visible?.tabs == panes, "the split stays")
        },
    ]

    /// Two pages side by side, the right one focused.
    private static func split(_ t: RegressionTest) async -> (SelfTestHTTPServer, BrowserWindowController, [Tab])? {
        guard let (server, port) = await t.server({ path, _ in
            var response = SelfTestHTTPServer.Response()
            response.body = Data("<!doctype html><title>\(path)</title>".utf8)
            return response
        }) else { return nil }
        let window = t.window()
        guard let left = await t.tab("http://127.0.0.1:\(port)/left", in: window),
              let right = await t.tab("http://localhost:\(port)/right", in: window) else { return nil }
        window.splits.makeSplit(left, right, focus: right)
        t.layout(window)
        guard t.check(window.splits.visible?.tabs == [left, right] && window.model.selectedTab === right && left.keepAlive, "two panes") else { return nil }
        return (server, window, [left, right])
    }
}
#endif
