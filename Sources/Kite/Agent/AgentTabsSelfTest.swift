#if DEBUG
import AppKit
import WebKit

/// Where AI agents' tabs go, in every preset (AgentWorkspace, Model/AgentTabs.swift):
/// hidden by default (an off-screen window per agent), `new_tab(for_user: true)` as one
/// of the user's tabs, and with Show agents' tabs a tab group (Brave's strip, Arc's
/// Today list) named after the agent that never takes the user's selection, keyboard or session.
///
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO -KiteAgentTabsSelfTest YES
///
/// Drives the agent tools in process (no server, no approval), with data: pages only.
/// Prints "AGENT TABS SELFTEST: n passed, m failed". scripts/agent-test.sh runs it.
@MainActor
enum AgentTabsSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isTestBackground, LaunchArguments.bool("KiteAgentTabsSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(app: app)
            await runner.run()
            print(runner.log.joined(separator: "\n"))
            print("AGENT TABS SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        let tools = AgentTools()
        var log: [String] = []
        var passed = 0, failed = 0
        let workspace = AgentWorkspace.shared

        init(app: AppDelegate) { self.app = app }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; log.append("  ok   \(name)") } else { failed += 1; log.append("  FAIL \(name)") }
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func page(_ title: String) -> String {
            "data:text/html;charset=utf-8," + "<title>\(title)</title><h1>\(title)</h1>".addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        }

        /// A tool call as `client`; the JSON object it returned (or the text under "text").
        @discardableResult
        func call(_ name: String, _ args: [String: Any] = [:], as client: String = "Claude Code") async -> (json: [String: Any], text: String, error: Bool) {
            let output = await tools.call(name, args, client: client)
            let text = output.content.compactMap { $0["text"] as? String }.joined()
            let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
            return (json, text, output.isError)
        }

        func tab(_ json: [String: Any]) -> Tab? {
            guard let id = json["id"] as? Int, let uuid = tools.tabUUIDs[id] else { return nil }
            return app.windows.flatMap(\.model.allTabs).first { $0.id == uuid }
        }

        var userWindows: [BrowserWindowController] { app.windows.filter(workspace.isUserWindow) }
        var hiddenWindows: [BrowserWindowController] { app.windows.filter { AgentHeadless.isHiddenWindow($0.window) } }

        func offScreen(_ window: NSWindow?) -> Bool {
            guard let window else { return false }
            let screens = NSScreen.screens.map(\.frame).reduce(NSRect.zero) { $0.union($1) }
            return !window.frame.intersects(screens)
        }

        /// The session as it would be saved now (user windows only, agents' tabs left out).
        func sessionText() -> String {
            userWindows.map { controller in
                let record = controller.model.record
                let tabs = record.favorites + record.spaces.flatMap { $0.pinned + $0.tabs }
                return tabs.map { $0.url?.absoluteString ?? "" }.joined(separator: " ")
                    + (record.groups ?? []).map(\.title).joined(separator: " ")
                    + record.spaces.flatMap { $0.folders ?? [] }.map(\.name).joined(separator: " ")
            }.joined(separator: " ")
        }

        func run() async {
            let isolated = BrowserModel(isPrivate: false)
            let claimed = Tab(url: URL(string: "https://takeover.invalid/"))
            isolated.insertAgentTab(claimed, client: "test")
            check(isolated.record.allTabs.isEmpty, "agent tabs start outside the session")
            isolated.togglePin(claimed)
            let child = Tab(url: claimed.url)
            isolated.insert(child, after: claimed, select: false)
            check(claimed.agentClient == nil && child.agentClient == nil && isolated.record.allTabs.count == 2,
                  "pinning takes ownership and keeps the tab and its children on restart")
            let grouped = Tab(url: claimed.url)
            isolated.insertAgentTab(grouped, client: "test")
            let group = isolated.createGroup(with: [grouped])
            check(grouped.agentClient == nil && grouped.groupID == group.id && isolated.record.allTabs.count == 3,
                  "moving to a personal group keeps the tab on restart")
            Preferences.shared.agentTabsVisible = false
            // The user's window, with a page of theirs in front.
            let user = userWindows.first ?? app.openWindow(model: BrowserModel(isPrivate: false))
            let mine = user.model.newTab(url: URL(string: page("User Page")), select: true)
            user.showSelectedTab()
            await sleep(0.5)
            let key = NSApp.keyWindow
            check(!AgentTools.agentMayChange("agentTabsVisible"), "agents can't change Show agents’ tabs (settings_set refuses agent*)")

            for preset in [Interface.brave, .arc] {
                log.append("[\(preset.rawValue)]")
                Preferences.shared.interface = preset
                await sleep(0.4)
                if !user.model.contains(mine) { break }
                user.model.select(mine)
                await presetChecks(preset, user: user, mine: mine)
                check(NSApp.keyWindow === key, "\(preset.rawValue): no window took the keyboard")
            }
            await forUser(user)
            await networkIdle()
            await AgentUserTabChecks.run(app, user, check)   // Agent/AgentUserTabChecks.swift
            await keptAwake()
            await screenshotOffMain()
            await help(user, mine)
        }

        /// ask_user: the agent's live page visits the user's window and goes home; the user's page is back in front.
        func help(_ user: BrowserWindowController, _ mine: Tab) async {
            for visible in [false, true] {
                let name = visible ? "ask_user, agents’ tabs shown" : "ask_user"
                Preferences.shared.agentTabsVisible = visible
                await sleep(0.2)
                user.model.select(mine)
                let opened = await call("new_tab", ["url": page("Captcha")], as: "Helper")
                guard let theirs = tab(opened.json), let live = theirs.webView else { check(false, "\(name): a page"); return }
                let home = theirs.owner
                let loan = AgentPageLoan(theirs)
                loan.show()
                await sleep(0.2)
                check(user.model.selectedTab === theirs && theirs.webView === live && live.window === user.window,
                      "\(name): Show Page puts the live page in the user's window")
                loan.show()   // pressed again
                loan.giveBack()
                await sleep(0.2)
                check(user.model.selectedTab === mine && theirs.webView === live, "\(name): afterwards the user's own page is in front")
                check(visible ? theirs.owner === home && user.model.isAgentTab(theirs) : theirs.owner !== user.model && AgentHeadless.isHiddenWindow(live.window),
                      "\(name): and the agent's page is where it was")
                let title = await call("evaluate_js", ["script": "document.title"], as: "Helper")
                check(title.text.hasPrefix("Captcha"), "\(name): the agent goes on there (\(title.text.prefix(60)))")
                AgentHelp.testAnswer = .done(reply: "123456")
                let answered = await call("ask_user", ["message": "Type the code from your phone.", "reply": true], as: "Helper")
                check(answered.text == "The user answered: 123456" && user.model.selectedTab === mine, "\(name): the answer reaches the agent (\(answered.text.prefix(80)))")
                AgentHelp.testAnswer = .declined
                let refused = await call("ask_user", ["message": "Solve the captcha."], as: "Helper")
                check(!refused.error && refused.text.contains("can't do it"), "\(name): so does a no")
                AgentHelp.testAnswer = .done(reply: "")
                await call("close_tab", ["tab": opened.json["id"] ?? 0], as: "Helper")
            }
            Preferences.shared.agentTabsVisible = false
            guard let folder = LaunchArguments.string("KiteAgentHelpShots") else { return }
            for (name, look) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                for reply in [false, true] {
                    let panel = AgentHelpPanel(client: "Claude Code", message: reply ? "The bank sent a code to your phone. What is it?"
                        : "This shop asks for a captcha before it shows the order. Please solve it on the page, then come back here.",
                                               wantsReply: reply, showPage: {})
                    panel.appearance = NSAppearance(named: look)
                    panel.setFrameOrigin(AgentHeadless.offscreenOrigin)
                    panel.orderBack(nil)
                    await sleep(0.3)
                    if let view = panel.contentView?.superview, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                        view.cacheDisplay(in: view.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("help-\(name)\(reply ? "-reply" : "").png"))
                    }
                    panel.close()
                }
            }
        }

        /// Drawing, scaling and compressing a full-page screenshot is not the main thread's work.
        func screenshotOffMain() async {
            func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }   // this (the main) thread's, ms
            let noise = "<title>noise</title><canvas width=1200 height=2400></canvas><script>const c=document.querySelector('canvas').getContext('2d'),"
                + "d=c.createImageData(1200,2400),w=new Uint32Array(d.data.buffer);for(let i=0;i<w.length;i++)w[i]=0xff000000|Math.random()*0xffffff;c.putImageData(d,0,0)</script>"
            let opened = await call("new_tab", ["url": "data:text/html;charset=utf-8," + noise.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!])
            guard let id = opened.json["id"] else { check(false, "screenshot: new_tab (\(opened.text.prefix(120)))"); return }
            var start = cpu()
            let output = await tools.call("screenshot", ["tab": id, "full_page": true], client: "Claude Code")
            let used = cpu() - start
            let data = output.content.compactMap { $0["data"] as? String }.first.flatMap { Data(base64Encoded: $0) } ?? Data()
            guard let image = NSBitmapImageRep(data: data)?.cgImage else { check(false, "screenshot: an image"); return }
            start = cpu()
            _ = AgentTools.encode(image, format: "png", quality: 1)
            let encoding = cpu() - start
            check(used < encoding / 2, "a full-page screenshot costs the main thread \(Int(used)) ms (compressing it alone takes \(Int(encoding)) ms)")
            _ = await call("close_tab", ["tab": id])
        }

        /// Agents at work exempt Kite from App Nap, from the first request to the last session's end.
        func keptAwake() async {
            let hub = AgentHub.shared
            func post(_ message: String, _ session: String?) async -> HTTPResponse {
                await hub.handlePost(body: Data(message.utf8), sessionID: session, userAgent: "test", protocolVersion: nil)
            }
            check(!hub.isKeptAwake, "no agent: macOS may throttle a covered Kite")
            _ = await post(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#, nil)
            check(!hub.isKeptAwake, "…also after a request without a session")
            let reply = await post(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"awake"}}}"#, nil)
            let id = reply.headers["Mcp-Session-Id"]
            _ = await post(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#, id)
            check(id != nil && hub.isKeptAwake, "an agent's session: it may not")
            hub.sessions[id ?? ""]?.lastSeen = Date().addingTimeInterval(-AgentHub.idleTimeout - 1)
            hub.restIfQuiet()
            check(!hub.isKeptAwake, "…until the agent has been quiet for a while")
            _ = await post(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#, id)
            check(hub.isKeptAwake, "…and again from its next request")
            hub.endSession(id)
            check(!hub.isKeptAwake, "…or its session ends")
        }

        /// wait_for_load(until: networkidle): an XHR whose send() throws (never opened)
        /// isn't counted as a request still running (AgentLogs).
        func networkIdle() async {
            let opened = await call("new_tab", ["url": page("Idle")])
            guard let id = opened.json["id"] else { check(false, "networkidle: new_tab (\(opened.text.prefix(120)))"); return }
            let html = "<title>xhr</title><script>try { new XMLHttpRequest().send() } catch (e) {}</script>"
            _ = await call("navigate", ["tab": id, "url": "data:text/html;charset=utf-8," + html.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!])
            let idle = await call("wait_for_load", ["tab": id, "until": "networkidle", "timeout": 5])
            check(idle.text.hasPrefix("Network idle"), "networkidle: a throwing XHR send() isn't left counted as running (\(idle.text.prefix(80)))")
            _ = await call("close_tab", ["tab": id])
        }

        /// One agent's page no call uses any more rests and sleeps although another page is in use
        /// (agents share client names and windows), and the next call on it finds it loaded again.
        func pagesRestOneByOne(_ name: String, _ window: BrowserWindowController?) async {
            func visibility(_ tab: Tab?) async -> String {
                guard let webView = tab?.webView else { return "no page" }
                return await withCheckedContinuation { done in
                    webView.evaluateJavaScript("document.visibilityState") { value, _ in done.resume(returning: value as? String ?? "?") }
                }
            }
            guard let window, let busy = window.model.selectedTab, let busyID = tools.tabNumbers[busy.id] else { check(false, "\(name): an agent's page to leave"); return }
            let opened = await call("new_tab", ["url": page("Left Behind")])
            guard let left = tab(opened.json), let leftID = opened.json["id"] as? Int, let leftView = left.webView, window.model.selectedTab === left else {
                check(false, "\(name): a second page in the agent's window (\(opened.text.prefix(80)))"); return
            }
            await call("evaluate_js", ["script": "document.title", "tab": busyID])
            tools.restUnusedPages()
            await sleep(0.3)
            check(await visibility(left) == "visible" && busy.webView?.configuration.preferences.hiddenPagePolicy == HiddenPagePolicy.none,
                  "\(name): pages agents used in the last \(Int(AgentHub.idleTimeout / 60)) min keep running")
            AgentHooks.setUsedForTesting(leftView, secondsAgo: AgentHub.idleTimeout + 1)
            tools.restUnusedPages()
            await sleep(0.5)
            check(await visibility(left) == "hidden", "\(name): a page no agent uses rests while agents use others")
            check(busy.webView?.configuration.preferences.hiddenPagePolicy == HiddenPagePolicy.none, "\(name): …the page in use keeps running")
            await call("evaluate_js", ["script": "document.title", "tab": busyID])
            check(await visibility(left) == "hidden", "\(name): …and a call on another page doesn't wake it")
            // Asleep after `agentIdleSeconds`, though its window shows it (off-screen); not before, and not the page in use.
            left.lastActive = Date().addingTimeInterval(-TabLifecycle.agentIdleSeconds + 60)
            TabLifecycle.shared.sweep(olderThan: nil)
            check(left.isLive, "\(name): an agent's page unused for less than \(Int(TabLifecycle.agentIdleSeconds / 60)) min stays loaded")
            let pid = TaskManager.webProcessID(leftView) ?? 0
            for tab in [left, busy] { tab.lastActive = Date().addingTimeInterval(-TabLifecycle.agentIdleSeconds - 60) }
            TabLifecycle.shared.sweep(olderThan: nil)
            check(!left.isLive && busy.isLive, "\(name): …after that it sleeps, the page in use doesn't")
            for _ in 0..<50 where pid > 0 && kill(pid, 0) == 0 { await sleep(0.1) }
            check(pid > 0 && kill(pid, 0) != 0, "\(name): …and its web content process exits")
            let read = await call("get_text", ["tab": leftID])
            check(!read.error && read.text.contains("Left Behind"), "\(name): the agent's next call loads it again first (\(read.text.prefix(80)))")
            check(await visibility(left) == "visible" && left.webView?.window === window.window, "\(name): …back in its window, visible to itself")
            await call("close_tab", ["tab": leftID])
            window.model.select(busy)
        }

        func presetChecks(_ preset: Interface, user: BrowserWindowController, mine: Tab) async {
            let name = preset.rawValue
            Preferences.shared.agentTabsVisible = false
            await sleep(0.1)

            // Hidden by default: an off-screen window of the agent's own.
            let first = await call("new_tab", ["url": page("Agent A")])
            let a = tab(first.json)
            check(!first.error && first.json["hidden"] as? Bool == true && first.json["agent"] as? String == "Claude Code",
                  "\(name): new_tab opens the agent's own hidden tab (\(first.text.prefix(160)))")
            check(a.map { !user.model.contains($0) } == true && user.model.selectedTab === mine,
                  "\(name): the user's window and selection are untouched")
            let hidden = a.flatMap { tab in app.windows.first { $0.model.contains(tab) } }
            check(hidden.map { AgentHeadless.isHiddenWindow($0.window) && offScreen($0.window) && NSApp.keyWindow !== $0.window } == true,
                  "\(name): it lives in an off-screen window")
            check(WebFeatureFlags.rendersNear60(a?.webView) == true && AdaptiveFrameRate.isOffscreen(a?.webView)
                  && !AdaptiveFrameRate.isOffscreen(mine.webView),
                  "\(name): its page renders near 60 fps whatever the input (nobody sees it), the user's adapts to input")
            check(!sessionText().contains("Agent A"), "\(name): never in the saved session")
            // Tools without `tab` act on the agent's tab, never the user's.
            let nav = await call("navigate", ["url": page("Agent B")])
            check(!nav.error && a?.webView?.url?.absoluteString.contains("Agent%20B") == true,
                  "\(name): navigate without tab goes to the agent's tab (\(nav.text.prefix(120)))")
            check(mine.url?.absoluteString.contains("User") == true && user.model.selectedTab === mine, "\(name): the user's tab keeps its page")
            let title = await call("evaluate_js", ["script": "document.title"])
            check(title.text.contains("Agent B"), "\(name): reading without tab reads the agent's page (\(title.text.prefix(60)))")
            // An agent gone quiet: its off-screen page rests (hidden to WebKit, no rendering);
            // its next call wakes it, visible again as before.
            if let webView = a?.webView {
                func pageVisibility() async -> String {
                    await withCheckedContinuation { done in
                        webView.evaluateJavaScript("document.visibilityState") { value, _ in done.resume(returning: value as? String ?? "?") }
                    }
                }
                check(await pageVisibility() == "visible", "\(name): an agent's off-screen page acts as visible")
                tools.restPages()
                await sleep(0.5)
                let rested = await pageVisibility()
                check(rested == "hidden", "\(name): a quiet agent's page rests (\(rested))")
                let woken = await call("evaluate_js", ["script": "document.visibilityState"])
                check(woken.text.contains("visible"), "\(name): the agent's next call wakes it (\(woken.text.prefix(40)))")
            }
            await pagesRestOneByOne(name, hidden)
            // Another agent: a window of its own. An agent with no tab yet gets one from navigate.
            let codex = await call("new_tab", ["url": page("Codex Page")], as: "Codex")
            let c = tab(codex.json)
            let codexWindow = c.flatMap { tab in app.windows.first { $0.model.contains(tab) } }
            check(codexWindow != nil && codexWindow !== hidden && codexWindow.map { AgentHeadless.isHiddenWindow($0.window) } == true,
                  "\(name): each agent gets its own hidden window")
            let cursor = await call("navigate", ["url": page("Cursor Page")], as: "Cursor")
            check(!cursor.error && user.model.selectedTab === mine && !(mine.url?.absoluteString.contains("Cursor") ?? true),
                  "\(name): an agent's first navigate opens its own tab, not the user's (\(cursor.text.prefix(80)))")
            check(c?.webView?.url?.absoluteString.contains("Codex") == true && cursor.text.contains("Cursor"),
                  "\(name): …nor another agent's (Codex keeps its page)")
            let list = await tools.call("list_tabs", [:], client: "Claude Code")
            let rows = (try? JSONSerialization.jsonObject(with: Data((list.content.first?["text"] as? String ?? "").utf8))) as? [[String: Any]] ?? []
            check(rows.contains { $0["user_front"] as? Bool == true && ($0["url"] as? String ?? "").contains("User") },
                  "\(name): list_tabs marks the tab the user is looking at (user_front)")

            // Show agents' tabs: the agent's tabs move into its group / folder in the user's window.
            Preferences.shared.agentTabsVisible = true
            await sleep(0.3)
            check(a.map(user.model.isAgentTab) == true && hidden.map { !app.windows.contains($0) } == true,
                  "\(name): turning Show agents’ tabs on moves them into the user's window")
            check(containerName(user.model, a) == "Claude Code" && containerName(user.model, c) == "Codex",
                  "\(name): in a group named after each agent (\(containerName(user.model, a) ?? "-"), \(containerName(user.model, c) ?? "-"))")
            check(user.model.selectedTab === mine, "\(name): …without taking the user's selection")
            check(!AdaptiveFrameRate.isOffscreen(a?.webView) && WebFeatureFlags.rendersNear60(a?.webView) == AdaptiveFrameRate.restValue,
                  "\(name): …where their pages adapt to input like the user's")
            let group = user.model.groups.first { $0.agentClient == "Claude Code" }
            check(group?.title == "Claude Code" && group.map { user.model.tabs(in: $0).contains { $0 === a } } == true
                  && a?.kind == .normal && a?.folderID == nil && !user.model.currentSpace.folders.contains { $0.agentClient != nil },
                  "\(name): a tab group with the agent's tabs (no folder)")
            if preset.isSidebarStyle {
                // Arc: the group sits in the Today list, after the user's tabs.
                let today = user.model.currentSpace.tabs
                check(a.map { today.contains($0) } == true && today.last.map(user.model.isAgentTab) == true
                      && user.model.liveGroups.contains { $0.agentClient == "Claude Code" },
                      "\(name): Arc: the group is in Today, below the user's tabs")
                // Clear and auto-archive leave the agent's group alone.
                // (The user's page sits in Pinned meanwhile, so Clear keeps it for the next checks.)
                user.model.move(mine, to: .pinned, index: 0)
                let spare = user.model.newTab(url: URL(string: page("Clear Me")), select: false)
                user.model.clearTodayTabs()
                check(!user.model.contains(spare) && a.map(user.model.isAgentTab) == true && user.model.agentTabs(of: "Claude Code").count >= 1,
                      "\(name): Arc: Clear closes the user's Today tabs, not the agent's group")
                user.model.move(mine, to: .tabs, index: 0)
                user.model.select(mine)
                for tab in user.model.agentTabs() { tab.lastActive = .distantPast; tab.openedAt = .distantPast }
                let hours = Preferences.shared.arcArchiveAfterHours, since = Preferences.shared.interfaceSince
                Preferences.shared.arcArchiveAfterHours = 1
                Preferences.shared.interfaceSince = .distantPast
                user.unloadIdleTabsIfNeeded(force: true)
                Preferences.shared.arcArchiveAfterHours = hours
                Preferences.shared.interfaceSince = since
                check(a.map(user.model.isAgentTab) == true && a?.isLive == true, "\(name): Arc: auto-unload never closes or unloads an agent's tabs")
            }
            let second = await call("new_tab", ["url": page("Agent C")])
            let b = tab(second.json)
            check(!second.error && b.map(user.model.isAgentTab) == true && containerName(user.model, b) == "Claude Code"
                  && second.json["hidden"] == nil && user.model.selectedTab === mine,
                  "\(name): a new agent tab joins the group, unselected (\(second.text.prefix(120)))")
            // A page in an agent's tab opens a tab (link, window.open): the agent's too, never selected.
            if let b {
                let popup = user.model.newTab(url: URL(string: page("Popup")), select: true, after: b)
                check(popup.agentClient == "Claude Code" && user.model.isAgentTab(popup) && user.model.selectedTab === mine,
                      "\(name): a tab an agent's page opens stays in its group, unselected")
                user.model.close(popup)
                check(!user.model.recentlyClosed.contains { $0.url?.absoluteString.contains("Popup") == true },
                      "\(name): closed agent tabs are not offered by ⇧⌘T")
            }
            await screenshot(user, name)
            let switched = await call("switch_tab", ["tab": second.json["id"] ?? 0])
            check(!switched.error && user.model.selectedTab === mine, "\(name): switch_tab never selects an agent's tab in the user's window")
            let read = await call("evaluate_js", ["script": "document.title"])
            check(read.text.contains("Agent C"), "\(name): …but makes it the agent's current tab (\(read.text.prefix(40)))")
            check(!sessionText().contains("Agent") && !sessionText().contains("Claude Code"), "\(name): agents' tabs, groups and folders are left out of the session")
            // The user watching: clicking an agent's tab selects it like any tab.
            if let b {
                user.model.select(b)
                check(user.model.selectedTab === b, "\(name): the user can click an agent's tab to watch it")
                user.model.select(mine)
            }
            // The user closing their own tab: the next one is theirs, never an agent's.
            let spare = user.model.newTab(url: URL(string: page("User Spare")), select: true)
            user.model.close(spare)
            check(user.model.selectedTab.map { !user.model.isAgentTab($0) } ?? true, "\(name): closing the user's tab never selects an agent's tab")
            user.model.select(mine)

            // Off again: back to their hidden windows.
            Preferences.shared.agentTabsVisible = false
            await sleep(0.3)
            check(user.model.agentTabs().isEmpty && a.map { !user.model.contains($0) } == true
                  && a.flatMap { tab in app.windows.first { $0.model.contains(tab) } }.map { AgentHeadless.isHiddenWindow($0.window) } == true,
                  "\(name): turning it off moves the agents' tabs back off-screen")
            check(!user.model.groups.contains { $0.agentClient != nil } && !user.model.spaces.contains { $0.folders.contains { $0.agentClient != nil } },
                  "\(name): the agents' groups and folders are gone")
            check(user.model.selectedTab === mine, "\(name): the user's selection never moved")

            // Layout switch with agents' tabs shown: groups become folders and back.
            Preferences.shared.agentTabsVisible = true
            await sleep(0.2)
            let other: Interface = preset.isSidebarStyle ? .brave : .arc
            Preferences.shared.interface = other
            await sleep(0.4)
            check(a.map { $0.groupID != nil && $0.folderID == nil && $0.kind == .normal } == true
                  && containerName(user.model, a) == "Claude Code" && user.model.selectedTab === mine,
                  "\(name) → \(other.rawValue): the agent's tabs stay in a group")
            Preferences.shared.interface = preset
            await sleep(0.3)
            if preset.isSidebarStyle, let a {
                // An agent's folder from an older Kite (Arc used folders): becomes a group.
                user.model.removeAgentTab(a)
                let space = user.model.currentSpace
                let folder = PinnedFolder(name: "Claude Code", position: space.pinned.filter { space.isTopLevel($0) }.count)
                folder.agentClient = "Claude Code"
                space.folders.append(folder)
                a.owner = user.model
                a.agentClient = "Claude Code"
                a.kind = .pinned
                a.folderID = folder.id
                space.pinned.append(a)
                user.model.structureDidChange()
                check(user.model.isAgentTab(a), "\(name): (an old agent folder is set up)")
                user.model.relayoutAgentTabs()
                check(a.kind == .normal && a.folderID == nil && containerName(user.model, a) == "Claude Code"
                      && !space.folders.contains { $0.agentClient != nil } && !space.pinned.contains(a) && user.model.selectedTab === mine,
                      "\(name): an old agent folder migrates to a group named after the agent")
            }

            // Done with this preset: the agents close their tabs.
            for client in ["Claude Code", "Codex", "Cursor"] {
                let mine = await tools.call("list_tabs", [:], client: client)
                let all = (try? JSONSerialization.jsonObject(with: Data((mine.content.first?["text"] as? String ?? "").utf8))) as? [[String: Any]] ?? []
                for row in all where row["agent"] as? String == client { await call("close_tab", ["tab": row["id"] ?? 0], as: client) }
            }
            Preferences.shared.agentTabsVisible = false
            await sleep(0.2)
            check(user.model.agentTabs().isEmpty && user.model.selectedTab === mine, "\(name): agents closed their tabs; the user's stays selected")
        }

        /// `-KiteAgentTabsScreenshots <dir>`: the user's window with the agents' group / folder.
        func screenshot(_ controller: BrowserWindowController, _ name: String) async {
            guard let dir = LaunchArguments.string("KiteAgentTabsScreenshots"), let view = controller.window?.contentView?.superview else { return }
            await sleep(0.5)
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            let file = URL(fileURLWithPath: dir).appendingPathComponent("agent-tabs-\(name).png")
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? rep.representation(using: .png, properties: [:])?.write(to: file)
            log.append("       screenshot \(file.path)")
        }

        func containerName(_ model: BrowserModel, _ tab: Tab?) -> String? {
            guard let tab else { return nil }
            if let group = model.group(for: tab), group.agentClient != nil { return group.title }
            if let id = tab.folderID, let folder = model.space(of: tab)?.folders.first(where: { $0.id == id }), folder.agentClient != nil { return folder.name }
            return nil
        }

        /// `new_tab(for_user: true)`: a normal tab of the user's, in front of them.
        func forUser(_ user: BrowserWindowController) async {
            log.append("[for_user]")
            let shown = await call("new_tab", ["url": page("For You"), "for_user": true])
            let t = tab(shown.json)
            check(!shown.error && t.map { user.model.contains($0) && user.model.selectedTab === $0 } == true,
                  "for_user: opens in the user's window, selected (\(shown.text.prefix(120)))")
            check(t?.agentClient == nil && t.map { !user.model.isAgentTab($0) } == true && shown.json["hidden"] == nil,
                  "for_user: a normal tab of the user's, not the agent's")
            check(sessionText().contains("For%20You"), "for_user: saved with the user's session")
            check(offScreen(user.window) || !(user.window?.isKeyWindow ?? false) || AppDelegate.isTestBackground,
                  "for_user: test runs keep the window off-screen")
        }
    }
}
#endif
