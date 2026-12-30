#if DEBUG
import AppKit
import WebKit

/// What an agent may do to the user's own tabs (run by `-KiteAgentTabsSelfTest YES`): dialogs, sign-ins and
/// permission requests there are the user's unless the agent's own call caused them, `auto` never answers
/// them, the tab is an ordinary tab again after the agent leaves, and duplicate_tab / reopen_tab never change
/// the user's front tab.
@MainActor
enum AgentUserTabChecks {
    static func run(_ app: AppDelegate, _ user: BrowserWindowController, _ check: (Bool, String) -> Void) async {
        let checks = Checks(app: app, user: user, tools: AgentTools())
        // An agent that is connected (AgentHub.isActive), as in real use. Test runs approve it without a prompt.
        let hello = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"Claude Code"}}}"#.utf8)
        let reply = await AgentHub.shared.handlePost(body: hello, sessionID: nil, userAgent: "test", protocolVersion: nil)
        let other = await AgentHub.shared.handlePost(body: hello, sessionID: nil, userAgent: "test", protocolVersion: nil)
        guard let id = reply.headers["Mcp-Session-Id"], let session = AgentHub.shared.sessions[id],
              let otherID = other.headers["Mcp-Session-Id"], let second = AgentHub.shared.sessions[otherID] else { check(false, "user tabs: a connected agent"); return }
        guard let server = try? SelfTestHTTPServer(route: { path in
            switch path.split(separator: "?").first.map(String.init) ?? path {
            case "/auth": return .init(status: "401 Unauthorized", body: Data("denied".utf8), headers: ["WWW-Authenticate": "Basic realm=\"Kite\""])
            default: return .init(body: Data("""
                <!doctype html><title>\(path)</title><button id=b onclick="document.title = 'agent:' + confirm('Delete it?')">Delete</button>
                <button id=two onclick="document.title = 'two:' + confirm('One') + confirm('Two')">Two</button>
                <button id=later onclick="setTimeout(() => document.title = 'late:' + confirm('Later?'), 900)">Later</button>
                <button id=ask onclick="document.title = 'text:' + prompt('Name?', 'nobody')">Ask</button>
                """.utf8))
            }
        }) else { check(false, "user tabs: server"); return }
        checks.base = "http://127.0.0.1:\(await server.start())"
        checks.session = session
        await checks.dialogs(check, second)
        await checks.signIn(check)
        await checks.released(check)
        await checks.copies(check)
        AgentHooks.userActedForTesting = nil
        for id in [id, otherID] { AgentHub.shared.endSession(id) }
    }

    @MainActor private final class Checks {
        let app: AppDelegate
        let user: BrowserWindowController
        let tools: AgentTools
        var session: AgentHub.Session!
        var base = ""

        init(app: AppDelegate, user: BrowserWindowController, tools: AgentTools) { (self.app, self.user, self.tools) = (app, user, tools) }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        func poll(_ timeout: Double = 4, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if condition() { return true }; await sleep(0.05) }
            return condition()
        }
        @discardableResult
        func call(_ name: String, _ args: [String: Any] = [:], as session: AgentHub.Session? = nil) async -> (json: [String: Any], text: String, error: Bool) {
            let session = session ?? self.session!
            let output = await AgentHub.$current.withValue(session) { await tools.call(name, args, client: session.client) }
            let text = output.content.compactMap { $0["text"] as? String }.joined()
            return ((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:], text, output.isError)
        }
        func open(_ path: String) async -> (Tab, Int) {
            let tab = user.model.newTab(url: URL(string: base + path), select: true)
            user.showSelectedTab()
            _ = await poll(8) { tab.title == path && tab.webView?.isLoading == false }
            return (tab, tools.number(tab))
        }
        var sheet: NSWindow? { user.window?.attachedSheet }
        func close(_ button: NSApplication.ModalResponse) { if let sheet { user.window?.endSheet(sheet, returnCode: button) } }
        /// The page does something by itself, or because the user clicked: no agent call involved.
        func page(_ tab: Tab, _ script: String) { tab.webView?.evaluateJavaScript(script, in: nil, in: .page) { _ in } }

        func dialogs(_ check: (Bool, String) -> Void, _ second: AgentHub.Session) async {
            AgentHooks.userActedForTesting = false
            let (tab, id) = await open("/user")
            await call("get_text", ["tab": id])
            await call("handle_dialog", ["auto": "accept"])
            page(tab, "setTimeout(() => document.title = 'user:' + confirm('Really?'), 50)")
            let asked = await poll { self.sheet != nil }
            check(asked && !tab.title.hasPrefix("user:"), "user tabs: with auto=accept on, a dialog in a tab the agent only read is the user's (\(tab.title))")
            let blocked = await call("get_text", ["tab": id])
            check(blocked.error && blocked.text.contains("Only the user can answer"), "user tabs: …the agent is told at once (\(blocked.text.prefix(90)))")
            let refused = await call("handle_dialog", ["tab": id, "accept": true])
            let blind = await call("handle_dialog", ["accept": true])
            check(refused.error && blind.error && sheet != nil, "user tabs: …and can't answer it (\(refused.text.prefix(60)))")
            close(.alertSecondButtonReturn)
            check(await poll { tab.title == "user:false" }, "user tabs: …the user's Cancel counts (\(tab.title))")

            // The agent was asked to click there: its call caused the dialog. Both see it, an explicit answer counts, auto doesn't.
            let clicked = await call("click", ["tab": id, "selector": "#b"])
            check(sheet != nil && tab.title == "user:false" && clicked.text.contains("Delete it?") && clicked.text.contains("handle_dialog"),
                  "user tabs: a dialog the agent's click opened waits, with auto=accept on, and the user sees it (\(clicked.text.suffix(120)))")
            let stranger = await call("handle_dialog", ["tab": id, "accept": true], as: second)
            check(stranger.error && sheet != nil, "user tabs: …another agent with the same name can't answer it")
            let answered = await call("handle_dialog", ["tab": id, "accept": true])
            let accepted = await poll { tab.title == "agent:true" }
            check(!answered.error && accepted && sheet == nil, "user tabs: …the agent that caused it can, explicitly (\(tab.title), \(answered.text.prefix(160)), sheet \(sheet != nil))")
            await call("click", ["tab": id, "selector": "#b"])
            close(.alertSecondButtonReturn)
            check(await poll { tab.title == "agent:false" }, "user tabs: …and so can the user")
            await call("click", ["tab": id, "selector": "#two"])
            await call("handle_dialog", ["accept": true])
            _ = await poll { self.sheet != nil }
            await call("handle_dialog", ["accept": false])
            check(await poll { tab.title == "two:truefalse" }, "user tabs: …also the next one its answer leads to (\(tab.title))")
            await call("click", ["tab": id, "selector": "#ask"])
            await call("handle_dialog", ["text": "Bob"])
            check(await poll { tab.title == "text:Bob" }, "user tabs: …and a prompt, with its text (\(tab.title))")

            // After the call, or with the user at work in the window: the user's.
            await call("click", ["tab": id, "selector": "#later", "timeout": 0])
            _ = await poll { self.sheet != nil }
            let late = await call("handle_dialog", ["tab": id, "accept": true])
            check(late.error && sheet != nil, "user tabs: a dialog that opens after the agent's call ended is the user's")
            close(.alertFirstButtonReturn)
            _ = await poll { tab.title == "late:true" }
            AgentHooks.userActedForTesting = true
            await call("click", ["tab": id, "selector": "#b"])
            let shared = await call("handle_dialog", ["tab": id, "accept": true])
            check(shared.error && sheet != nil, "user tabs: one that opens while the user clicks or types there is the user's")
            close(.alertSecondButtonReturn)
            _ = await poll { tab.title == "agent:false" }
            AgentHooks.userActedForTesting = false

            // The agent's own tab: auto still works.
            let own = await call("new_tab", ["url": base + "/own"])
            await call("click", ["selector": "#b"])
            let title = await call("evaluate_js", ["script": "document.title"])
            check(title.text.contains("agent:true"), "user tabs: in the agent's own tab auto=accept still answers (\(title.text.prefix(40)))")
            await call("handle_dialog", ["auto": "off"])
            await call("close_tab", ["tab": own.json["id"] ?? 0])
            user.model.close(tab)
        }

        func signIn(_ check: (Bool, String) -> Void) async {
            let (tab, id) = await open("/user2")
            await call("get_text", ["tab": id])
            tab.load(URL(string: base + "/auth")!)   // the user goes there
            _ = await poll { self.sheet != nil }
            check(sheet != nil && AgentHooks.prompts.isEmpty, "user tabs: a sign-in the user runs into shows their sheet only")
            close(.alertSecondButtonReturn)
            _ = await poll { tab.webView?.isLoading == false && self.sheet == nil }
            let went = await call("navigate", ["tab": id, "url": base + "/auth?agent", "timeout": 5])
            check(sheet != nil && went.text.contains("HTTP sign-in"), "user tabs: one the agent's navigate runs into is told to it, and the user sees the sheet (\(went.text.suffix(90)))")
            await call("handle_dialog", ["tab": id, "accept": false])
            check(await poll { self.sheet == nil && AgentHooks.prompts.isEmpty }, "user tabs: …either can answer")

            // A permission request never goes to an agent there, also in a background tab.
            let front = await open("/front").0
            check(tab.webView?.window == nil && !AgentHooks.runPermission("use your camera", origin: base, webView: tab.webView!, decide: { _ in }),
                  "user tabs: a permission request is the user's, also in the background")
            user.model.close(front)
            user.model.close(tab)
        }

        func released(_ check: (Bool, String) -> Void) async {
            let (tab, id) = await open("/user3")
            await call("evaluate_js", ["tab": id, "script": "1 + 1"])
            let view = tab.webView!
            check(AgentHooks.isControlled(view) && AgentHooks.isDriving(view), "user tabs: right after a call the tab counts as the agent's")
            page(tab, "console.log('while in use')")
            await sleep(0.3)
            AgentHooks.setUsedForTesting(view, secondsAgo: AgentHooks.userTabGrace + 1)
            check(!AgentHooks.isControlled(view) && !AgentHooks.isDriving(view), "user tabs: a minute after the last call it is an ordinary tab again")
            check(await AgentHooks.isMarked(view, .scripted), "user tabs: …but the page the agent's script ran in still gets no saved password")
            page(tab, "console.log('user-secret-line')")
            await sleep(0.3)
            let log = await call("console_log", ["tab": id])
            check(log.text.contains("while in use") && !log.text.contains("user-secret-line"), "user tabs: …and what it logged meanwhile never reaches the agent (\(log.text.prefix(80)))")
            check(AgentHooks.isControlled(view), "user tabs: the next call marks it again")
            AgentHooks.forgetUse()   // every agent is gone
            check(!AgentHooks.isControlled(view), "user tabs: it is released when the agents leave")

            let own = await call("new_tab", ["url": base + "/own2"])
            let ownTab = app.windows.flatMap(\.model.allTabs).first { self.tools.number($0) == own.json["id"] as? Int }
            if let ownView = ownTab?.webView {
                AgentHooks.setUsedForTesting(ownView, secondsAgo: 3600)
                check(AgentHooks.isControlled(ownView), "user tabs: the agent's own tab always counts as the agent's")
            } else { check(false, "user tabs: an agent's own tab") }
            await call("close_tab", ["tab": own.json["id"] ?? 0])
            user.model.close(tab)
        }

        /// duplicate_tab and reopen_tab, with agents' tabs hidden and shown.
        func copies(_ check: (Bool, String) -> Void) async {
            for shown in [false, true] {
                let name = shown ? "shown" : "hidden"
                Preferences.shared.agentTabsVisible = shown
                await sleep(0.2)
                let (gone, _) = await open("/closed-\(name)")
                user.model.close(gone)
                let (tab, id) = await open("/mine-\(name)")
                let count = user.model.allTabs.count, window = tools.number(user)
                func own(_ result: [String: Any]) -> Bool {
                    guard let copy = app.windows.flatMap(\.model.allTabs).first(where: { self.tools.number($0) == result["id"] as? Int }) else { return false }
                    return copy.agentClient == "Claude Code" && AgentWorkspace.isAgentOwned(copy) && copy !== tab && copy.webView?.url != nil
                        && (shown ? user.model.isAgentTab(copy) : !user.model.contains(copy)) && AgentWorkspace.shared.currentTab(for: "Claude Code") === copy
                }
                let copy = await call("duplicate_tab", ["tab": id])
                check(own(copy.json) && (copy.json["title"] as? String) == "/mine-\(name)", "\(name): duplicate_tab of a user's tab is the agent's own tab (\(copy.text.prefix(140)))")
                check(user.model.selectedTab === tab && copy.json["user_front"] == nil, "\(name): …and the user's front tab stays")
                let back = await call("reopen_tab", ["window": window])
                check(own(back.json) && (back.json["title"] as? String) == "/closed-\(name)", "\(name): reopen_tab opens the closed page as the agent's own tab (\(back.text.prefix(140)))")
                check(user.model.selectedTab === tab, "\(name): …the user's front tab stays")
                check(user.model.recentlyClosed.first?.url?.path == "/closed-\(name)" && user.model.allTabs.count == count + (shown ? 2 : 0),
                      "\(name): …and the user can still reopen theirs")
                let again = await call("duplicate_tab")   // the agent's own tab
                check(own(again.json) && user.model.selectedTab === tab, "\(name): duplicate_tab of the agent's tab too")
                for result in [copy, back, again] { await call("close_tab", ["tab": result.json["id"] ?? 0]) }
                user.model.close(tab)
            }
            Preferences.shared.agentTabsVisible = false
        }
    }
}
#endif
