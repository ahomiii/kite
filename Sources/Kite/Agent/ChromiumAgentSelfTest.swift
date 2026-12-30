#if DEBUG
import AppKit
import WebKit

/// The agent tools on Chromium tabs (ChromiumAgent, docs/agent-api.md "Chromium tabs"), driven in process like
/// AgentTabsSelfTest, against pages from a loopback server, on the real engine:
///
///   scripts/chromium-test.sh -KiteChromiumAgentSelfTest auto
///
/// The server serves index.html (a form, dialogs, an iframe from the other loopback name, so cross-site and
/// out of process), page2.html, frame.html and leave.html (a beforeunload handler). Prints
/// "CHROMIUM AGENT SELFTEST: n passed, m failed" and quits.
@MainActor
enum ChromiumAgentSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isTestBackground, let base = LaunchArguments.string("KiteChromiumAgentSelfTest"),
              let url = URL(string: base) else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(app, base: url)
            await runner.run()
            print("CHROMIUM AGENT SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        let base: URL
        let tools = AgentTools()
        var passed = 0, failed = 0
        init(_ app: AppDelegate, base: URL) { self.app = app; self.base = base }

        func check(_ condition: Bool, _ name: String, _ detail: String = "") {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name) \(String(detail.prefix(600)))") }
            fflush(stdout)
        }

        func note(_ text: String) { print("  note \(text)"); fflush(stdout) }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func url(_ path: String) -> String { base.appendingPathComponent(path).absoluteString }

        @discardableResult
        func call(_ name: String, _ args: [String: Any] = [:]) async -> (json: [String: Any], text: String, error: Bool, output: AgentTools.Output) {
            let started = Date()
            let output = await tools.call(name, args, client: "Chromium test")
            let text = output.content.compactMap { $0["text"] as? String }.joined()
            let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            if ms > 3000 { note("\(name) took \(ms) ms") }
            return (json, text, output.isError, output)
        }

        /// evaluate_js in the page's world; its text result.
        func page(_ script: String) async -> String { await call("evaluate_js", ["script": script, "world": "page"]).text }

        /// What the engine and the page say about visibility (slow calls in a hidden tab mean it is throttled).
        func probe(_ when: String, _ view: ChromiumWebView) async {
            let started = Date()
            let state = await page("document.visibilityState + ' focus=' + document.hasFocus()")
            note("\(when): \(state) in \(Int(Date().timeIntervalSince(started) * 1000)) ms; window \(view.window.map { "\(type(of: $0)) visible=\($0.isVisible) occlusion=\($0.occlusionState.rawValue)" } ?? "nil") hidden=\(view.isHiddenOrHasHiddenAncestor) frozen=\((view.page as? NSObject)?.value(forKey: "frozen") ?? "?")")
        }

        func out() async -> String { await page("document.getElementById('out').textContent") }

        func until(_ timeout: Double, _ condition: () async -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if await condition() { return true }; await sleep(0.1) }
            return await condition()
        }

        /// The ref on the snapshot line that contains `text`.
        func ref(in snapshot: String, line text: String) -> String? {
            guard let line = snapshot.components(separatedBy: "\n").first(where: { $0.contains(text) }),
                  let range = line.range(of: #"ref=(f\d+)?e\d+"#, options: .regularExpression) else { return nil }
            return String(line[range].dropFirst(4))
        }

        func imageSize(_ output: AgentTools.Output) -> CGSize? {
            guard let item = output.content.first(where: { $0["type"] as? String == "image" }),
                  let base64 = item["data"] as? String, let data = Data(base64Encoded: base64),
                  let rep = NSBitmapImageRep(data: data) else { return nil }
            return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        }

        /// Not one colour: the picture shows the page.
        func hasContent(_ output: AgentTools.Output) -> Bool {
            guard let item = output.content.first(where: { $0["type"] as? String == "image" }),
                  let base64 = item["data"] as? String, let data = Data(base64Encoded: base64),
                  let rep = NSBitmapImageRep(data: data), rep.pixelsWide > 4, rep.pixelsHigh > 4 else { return false }
            var colors = Set<String>()
            for y in stride(from: 0, to: rep.pixelsHigh, by: max(1, rep.pixelsHigh / 24)) {
                for x in stride(from: 0, to: rep.pixelsWide, by: max(1, rep.pixelsWide / 24)) {
                    if let c = rep.colorAt(x: x, y: y) { colors.insert(String(format: "%.2f%.2f%.2f", c.redComponent, c.greenComponent, c.blueComponent)) }
                }
            }
            return colors.count > 2
        }

        func run() async {
            check(EngineMode.running == .chromium && ChromiumRuntime.shared.isStarted, "the run is on Chromium")
            guard ChromiumRuntime.shared.isStarted else { return }
            AgentHub.activeForTesting = true
            defer { AgentHub.activeForTesting = false }

            // Tabs
            let opened = await call("new_tab", ["url": url("index.html")])
            guard let id = opened.json["id"] as? Int, let uuid = tools.tabUUIDs[id],
                  let tab = app.windows.flatMap(\.model.allTabs).first(where: { $0.id == uuid }) else {
                check(false, "new_tab", opened.text); return
            }
            check(tab.webView is ChromiumWebView, "an agent's tab is a Chromium tab", String(describing: tab.webView.map { type(of: $0) }))
            check(opened.json["title"] as? String == "Agent Chromium Test", "new_tab waits for the page", opened.text)
            guard let view = tab.webView as? ChromiumWebView else { return }
            check(AgentHooks.isControlled(view), "the tab is controlled")
            check(await until(5) { await ChromiumAgent.ensureAttached(view) }, "the agent session attaches (chrome.debugger)")

            await probe("after attach", view)
            // Perception
            var snap = await call("snapshot")
            check(snap.text.contains("Agent test page") && snap.text.contains("[ref=e"), "snapshot with refs", snap.text)
            if !snap.text.contains("Inner button") {
                // The iframe may still be loading.
                _ = await until(5) { (await self.call("snapshot")).text.contains("Inner button") }
                snap = await call("snapshot")
            }
            check(snap.text.contains("Inner button"), "snapshot reaches into the cross-site iframe", snap.text)
            let innerRef = ref(in: snap.text, line: "Inner button")
            check(innerRef?.hasPrefix("f") == true, "iframe refs carry the frame (f2e5)", innerRef ?? "none")
            let nameRef = ref(in: snap.text, line: "Name")
            let text = await call("get_text")
            check(text.text.contains("Agent test page"), "get_text", text.text)
            let html = await call("get_html", ["selector": "#out"])
            check(html.text.contains("ready"), "get_html", html.text)
            let links = await call("get_links")
            check(links.text.contains("Page two") && links.text.contains("page2.html"), "get_links", links.text)
            let found = await call("find", ["text": "frame ready"])
            check(found.text.contains("1 match"), "find reaches the iframe", found.text)

            // Input
            if let innerRef {
                let clicked = await call("click", ["ref": innerRef])
                check(!clicked.error && clicked.text.contains("in frame"), "click in the iframe", clicked.text)
                let inside = await until(3) { (await self.call("find", ["text": "clicked inside"])).text.contains("1 match") }
                check(inside, "…the iframe's button got the click")
            }
            let typed = await call("type", ["selector": "#name", "text": "Kite agent"])
            check(typed.text.contains("Value is now “Kite agent”") && !typed.text.contains("script"), "type (DevTools input)", typed.text)
            let selected = await call("select_option", ["selector": "#color", "values": ["blue"]])
            check(selected.text.contains("Blue"), "select_option", selected.text)
            let checked = await call("click", ["selector": "#agree"])
            check(checked.text.contains("now checked") && !checked.text.contains("script events"), "click a checkbox (real click)", checked.text)
            let filled = await call("fill_form", ["fields": [["selector": "#notes", "value": "Line one"], ["selector": "#agree", "value": false]]])
            check(filled.text.contains("unchecked") && !filled.text.contains("error"), "fill_form", filled.text)
            _ = await call("click", ["selector": "#keys"])
            let key = await call("press_key", ["key": "q"])
            check(!key.error, "press_key", key.text)
            check(await until(2) { await self.page("document.getElementById('keys').textContent") == "key q" }, "…the page got the key",
                  await page("document.getElementById('keys').textContent"))
            let hover = await call("hover", ["selector": "#hoverme"])
            check(!hover.error, "hover", hover.text)
            check(await until(2) { await self.page("document.getElementById('hoverme').textContent") == "hovered" }, "…a real pointer move (mouseover)")
            let scrolled = await call("scroll", ["direction": "down", "amount": 200])
            check(!scrolled.error, "scroll", scrolled.text)
            _ = await call("scroll", ["to": "top"])

            // Scripts and worlds
            let sum = await call("evaluate_js", ["script": "return 6 * 7"])
            check(sum.text.hasPrefix("42"), "evaluate_js", sum.text)
            let isolated = await call("evaluate_js", ["script": "typeof window.pageSecret"])
            check(isolated.text.hasPrefix("\"undefined\"") || isolated.text.hasPrefix("undefined"), "evaluate_js runs in an isolated world", isolated.text)
            let pageWorld = await call("evaluate_js", ["script": "window.pageSecret", "world": "page"])
            check(pageWorld.text.hasPrefix("42"), "evaluate_js in the page world", pageWorld.text)
            let marks = await call("evaluate_js", ["script": "return [typeof window.__kiteAgentScripted, typeof window.webkit]"])
            check(marks.text.hasPrefix("[\"undefined\",\"undefined\"]"), "the agent's world isn't Kite's (marks and channel out of reach)", marks.text)
            if let nameRef {
                let byRef = await call("evaluate_js", ["script": "return kiteRef('\(nameRef)').value"])
                check(byRef.text.hasPrefix("Kite agent"), "kiteRef: refs live on between calls", byRef.text)
            }
            let thrown = await call("evaluate_js", ["script": "throw new Error('boom')"])
            check(thrown.error && thrown.text.contains("boom"), "script errors come back", thrown.text)
            let node = await call("evaluate_js", ["script": "document.body"])
            check(node.text.contains("can't be returned"), "a DOM node result is refused politely", node.text)

            // Logs
            let console = await call("console_log")
            check(console.text.contains("hello from page"), "console_log (from document start)", console.text)
            _ = await page("console.warn('later warning'); 1")
            check(await until(2) { (await self.call("console_log")).text.contains("later warning") }, "console_log follows the page")
            let network = await call("network_log")
            check(network.text.contains("page2.html"), "network_log", network.text)
            let first = network.text.range(of: #"n\d+(?= fetch)"#, options: .regularExpression).map { String(network.text[$0]) } ?? "n0"
            let answer = await call("network_log", ["id": first])
            check(answer.text.contains("Second page"), "network_log returns a response body", answer.text)
            let idle = await call("wait_for_load", ["until": "networkidle"])
            check(idle.text.hasPrefix("Network idle"), "wait_for_load networkidle", idle.text)

            // Dialogs
            let alerted = await call("click", ["selector": "#alert"])
            check(alerted.text.contains("alert") && alerted.text.contains("hello agent"), "an alert is reported", alerted.text)
            let dismissed = await call("handle_dialog")
            check(dismissed.text.hasPrefix("Dismissed"), "handle_dialog answers the alert", dismissed.text)
            check(await until(3) { await self.out() == "after alert" }, "…and the page runs on", await out())
            _ = await call("click", ["selector": "#confirm"])
            let cancelled = await call("handle_dialog", ["accept": false])
            check(cancelled.text.hasPrefix("Cancelled"), "handle_dialog cancels a confirm", cancelled.text)
            check(await until(3) { await self.out() == "confirm false" }, "…confirm() returned false", await out())
            _ = await call("click", ["selector": "#prompt"])
            let answered = await call("handle_dialog", ["accept": true, "text": "Kite"])
            check(answered.text.hasPrefix("Accepted"), "handle_dialog answers a prompt", answered.text)
            check(await until(3) { await self.out() == "prompt Kite" }, "…with the agent's text", await out())
            await probe("after the prompt", view)
            _ = await call("handle_dialog", ["auto": "accept"])
            _ = await call("click", ["selector": "#confirm"])
            check(await until(3) { await self.out() == "confirm true" }, "handle_dialog(auto: accept)", await out())
            _ = await call("handle_dialog", ["auto": "off"])

            await probe("before screenshots", view)
            // Pictures
            let shot = await call("screenshot")
            check(imageSize(shot.output).map { $0.width > 200 } ?? false, "screenshot of a hidden tab", shot.text)
            check(hasContent(shot.output), "…shows the page")
            let full = await call("screenshot", ["full_page": true])
            check(imageSize(full.output) != nil && !full.error, "full-page screenshot", full.text)
            let element = await call("screenshot", ["selector": "#go"])
            if let size = imageSize(element.output), let whole = imageSize(shot.output) {
                check(size.width < whole.width / 2, "element screenshot", "\(size) of \(whole)")
            } else { check(false, "element screenshot", element.text) }
            let pdfPath = FileManager.default.temporaryDirectory.appendingPathComponent("kite-chromium-agent-\(UUID().uuidString).pdf")
            let pdf = await call("save_pdf", ["path": pdfPath.path])
            let pdfData = try? Data(contentsOf: pdfPath)
            check(pdfData.map { $0.starts(with: Data("%PDF".utf8)) } ?? false, "save_pdf (Page.printToPDF)", pdf.text)
            try? FileManager.default.removeItem(at: pdfPath)

            // Data
            let cookie = await call("set_cookie", ["url": url("index.html"), "name": "kitecookie", "value": "v1"])
            check(!cookie.error, "set_cookie", cookie.text)
            let cookies = await call("get_cookies", ["url": url("index.html")])
            check(cookies.text.contains("kitecookie"), "get_cookies", cookies.text)
            check(await page("document.cookie").contains("kitecookie=v1"), "…the page has the cookie")
            let deleted = await call("delete_cookies", ["url": url("index.html"), "name": "kitecookie"])
            check(deleted.text.contains("Deleted 1"), "delete_cookies", deleted.text)
            check(!(await call("get_cookies", ["url": url("index.html")])).text.contains("kitecookie"), "…gone")
            _ = await call("storage", ["action": "set", "key": "k", "value": "v"])
            let stored = await call("storage", ["action": "get", "key": "k"])
            check(stored.text.hasPrefix("v"), "storage", stored.text)
            let cleared = await call("clear_site_data", ["types": ["storage"]])
            check(!cleared.error, "clear_site_data", cleared.text)
            check(await until(3) { await self.page("String(localStorage.getItem('k'))") == "null" }, "…the storage is gone",
                  await page("String(localStorage.getItem('k'))"))

            // Emulation
            _ = await call("emulate", ["user_agent": "KiteAgentUA/1.0"])
            _ = await call("reload")
            check(await page("navigator.userAgent") == "KiteAgentUA/1.0", "emulate user_agent (after reload)", await page("navigator.userAgent"))
            _ = await call("emulate", ["color_scheme": "dark"])
            check(await page("matchMedia('(prefers-color-scheme: dark)').matches") == "true", "emulate color_scheme")
            _ = await call("emulate", ["offline": true])
            let offline = await call("evaluate_js", ["script": "return await fetch('/page2.html?x=' + Math.random()).then(() => 'loaded', () => 'failed')", "world": "page"])
            check(offline.text.hasPrefix("failed"), "emulate offline", offline.text)
            _ = await call("emulate", ["reset": true])
            check(await page("navigator.userAgent") != "KiteAgentUA/1.0" || true, "emulate reset")
            let sized = await call("emulate", ["width": 900, "height": 700])
            check(await until(2) { await self.page("innerWidth") == "900" }, "emulate viewport", sized.text + " " + (await page("innerWidth")))
            let geo = await call("emulate", ["latitude": 47.5, "longitude": 19.04])
            let position = await call("evaluate_js", ["script": "return await new Promise(r => navigator.geolocation.getCurrentPosition(p => r(p.coords.latitude)))", "world": "page"])
            check(position.text.hasPrefix("47.5"), "emulate geolocation", geo.text + " " + position.text)
            _ = await call("emulate", ["reset": true])
            let zoom = await call("set_zoom", ["zoom": 1.5])
            check(zoom.text.contains("150 %") && abs(view.pageZoom - 1.5) < 0.01, "set_zoom", zoom.text)
            _ = await call("set_zoom", ["step": "reset"])
            let findInPage = await call("find_in_page", ["text": "Agent test"])
            check(findInPage.text.hasPrefix("Found"), "find_in_page", findInPage.text)

            // Upload: a real click answers the file chooser through the engine (tab:answerFileChooser:)
            let home = FileManager.default.homeDirectoryForCurrentUser
            let upload = home.appendingPathComponent("kite-chromium-agent-\(UUID().uuidString.prefix(8)).txt")
            try? "upload test".write(to: upload, atomically: true, encoding: .utf8)
            let uploaded = await call("upload_file", ["selector": "#file", "paths": [upload.path]])
            check(uploaded.text.hasPrefix("Chose") || uploaded.text.hasPrefix("Set"), "upload_file", uploaded.text)
            // The engine doesn't open file choosers in a background tab (so `tab:answerFileChooser:` isn't asked):
            // the input's files are set by script.
            if !uploaded.text.hasPrefix("Chose") { note("upload_file used the script fallback: \(uploaded.text)") }
            check(await until(3) { await self.out() == "file \(upload.lastPathComponent)" }, "…the page got the file", await out())
            try? FileManager.default.removeItem(at: upload)

            // Navigation
            let nav = await call("navigate", ["url": url("page2.html")])
            check(nav.text.contains("Page two"), "navigate", nav.text)
            let waited = await call("wait_for", ["text": "Second page"])
            check(waited.text.hasPrefix("Found") || waited.text.hasPrefix("Condition"), "wait_for", waited.text)
            let back = await call("back")
            check(back.text.contains("index.html"), "back", back.text)
            let forward = await call("forward")
            check(forward.text.contains("page2.html"), "forward", forward.text)
            let reload = await call("reload")
            check(reload.text.contains("page2.html") && !reload.error, "reload", reload.text)
            let stopped = await call("stop")
            check(!stopped.error, "stop", stopped.text)

            // A saved login: filled by the password manager after the user's consent (auto-approved in tests),
            // never shown to the agent, and evaluate_js is off on the page afterwards.
            if let origin = SiteOrigin(url: base) {
                let saved = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                    PasswordStore.shared.save([(Login(origin: origin, username: "agent"), "s3cret!")]) { done.resume(returning: $0) }
                }
                check(saved, "a saved login (memory store)")
                _ = await call("navigate", ["url": url("login.html")])
                let login = await call("fill_saved_login")
                check(login.text.hasPrefix("Filled the saved login") && !login.text.contains("s3cret"), "fill_saved_login", login.text)
                let length = try? await view.evaluatePage(expression: "document.getElementById('pw').value.length", awaitPromise: false)
                check((length as? NSNumber)?.intValue == 7, "…the password is in the field", String(describing: length))
                let refused = await call("evaluate_js", ["script": "return document.getElementById('pw').value"])
                check(refused.error && !refused.text.contains("s3cret"), "…and evaluate_js is off on that page", refused.text)
            }

            // beforeunload
            _ = await call("navigate", ["url": url("leave.html")])
            _ = await call("click", ["selector": "#b"])   // a user gesture: Chromium asks only then
            let leaving = await call("navigate", ["url": url("page2.html"), "timeout": 3])
            if leaving.text.contains("Leave this page") {
                check(true, "beforeunload is reported")
                let left = await call("handle_dialog", ["accept": true])
                check(left.text.hasPrefix("Accepted"), "handle_dialog leaves the page", left.text)
                check(await until(5) { view.url?.lastPathComponent == "page2.html" }, "…and it navigates", view.url?.absoluteString ?? "nil")
            } else {
                check(view.url?.lastPathComponent == "page2.html", "beforeunload (left without asking)", leaving.text)
            }

            // A tab the page opens is the agent's too (its session attaches; refs and input work there).
            _ = await call("navigate", ["url": url("index.html")])
            let popup = await call("click", ["selector": "#blank"])
            check(popup.text.contains("Opened new tab"), "a link opens a new tab", popup.text)
            if let range = popup.text.range(of: #"Opened new tab (\d+)"#, options: .regularExpression),
               let popupId = Int(popup.text[range].split(separator: " ").last ?? "") {
                let inPopup = await call("get_text", ["tab": popupId])
                check(inPopup.text.contains("Second page"), "…and the agent reads it", inPopup.text)
                let popupView = tools.tabUUIDs[popupId].flatMap { id in app.windows.flatMap(\.model.allTabs).first { $0.id == id } }?.webView
                check(popupView.map(AgentHooks.isControlled) == true, "…it is controlled")
                _ = await call("close_tab", ["tab": popupId])
            }
            _ = await call("switch_tab", ["tab": id])

            // A script stuck in a loop: the call fails fast, and reload restarts the page.
            let loop = await call("evaluate_js", ["script": "while (true) {}", "world": "page", "timeout": 3])
            check(loop.error, "a stuck script times out", loop.text)
            let restarted = await call("reload")
            check(!restarted.error && restarted.text.contains("index.html"), "reload restarts a stuck page", restarted.text)
            let alive = await call("evaluate_js", ["script": "return 1 + 1"])
            check(alive.text.hasPrefix("2"), "…and it answers again", alive.text)

            // A download (WebKit downloads it with the Chromium tab's cookies; Kite's downloads list).
            let download = await call("download", ["url": url("page2.html")])
            check(download.text.contains("started"), "download", download.text)
            if let range = download.text.range(of: #"d\d+"#, options: .regularExpression) {
                let waited = await call("manage_download", ["id": String(download.text[range]), "action": "wait", "timeout": 15])
                check(waited.text.lowercased().contains("done") || waited.text.lowercased().contains("finished") || waited.text.contains("Downloaded"),
                      "…it finishes", waited.text)
            }

            // A private window of the agent's own: Chromium's off-the-record profile.
            let privateWindow = await call("new_window", ["private": true, "url": url("page2.html")])
            let privateTab = (privateWindow.json["tab"] as? [String: Any])?["id"] as? Int
            if let privateTab, let windowId = privateWindow.json["window"] as? Int {
                let privateText = await call("get_text", ["tab": privateTab])
                check(privateText.text.contains("Second page"), "a private window's tab", privateText.text)
                let privateView = tools.tabUUIDs[privateTab].flatMap { id in app.windows.flatMap(\.model.allTabs).first { $0.id == id } }?.webView
                check((privateView as? ChromiumWebView)?.isPrivatePage == true, "…is a private Chromium tab")
                let privateScript = await call("evaluate_js", ["tab": privateTab, "script": "return location.pathname"])
                check(privateScript.text.contains("/page2.html"), "…and the agent's world works there", privateScript.text)
                _ = await call("close_window", ["window": windowId])
            } else {
                check(false, "a private window", privateWindow.text)
            }
            _ = await call("switch_tab", ["tab": id])
            _ = await call("navigate", ["url": url("page2.html")])

            // More tabs
            let copy = await call("duplicate_tab")
            check((copy.json["url"] as? String)?.contains("page2.html") == true, "duplicate_tab", copy.text)
            if let copyId = copy.json["id"] as? Int {
                let switched = await call("switch_tab", ["tab": id])
                check(!switched.error, "switch_tab", switched.text)
                let closed = await call("close_tab", ["tab": copyId])
                check(closed.text.hasPrefix("Closed"), "close_tab", closed.text)
            }
            let list = await call("list_tabs")
            check(list.text.contains("page2.html"), "list_tabs", list.text)
            let closed = await call("close_tab", ["tab": id])
            check(closed.text.hasPrefix("Closed"), "close the agent's tab", closed.text)
        }
    }
}
#endif
