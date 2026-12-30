#if DEBUG
import AppKit
import SQLite3
import WebKit

/// Regression tests: AI agents' tools and tabs (see Regression.swift). Helpers: AgentRegressionKit.swift.
@MainActor
enum AgentRegression {
    static let group = RegressionGroup(name: "agent", cases: (pages + input + data + access + server).map {
        // Only for hangs: on a busy Mac Chromium takes many seconds to show a run's first page.
        var item = $0
        item.timeout = max(item.timeout, 45)
        return item
    })

    // MARK: Reading pages and tabs

    private static let pages: [RegressionCase] = [
        RegressionCase("14529a94 crashed-page", "A call on a page that crashed waited and never said that it had crashed", engine: .webkit) { t in
            let kit = AgentRegressionKit(t)
            guard let (_, port) = await t.server({ path, _ in
                path == "/slow" ? .init(delay: nil) : .init(body: Data("<!doctype html><title>p</title><button id=b onclick=\"location = '/slow'\">Go</button>".utf8))
            }), let tab = await kit.open(url: "http://127.0.0.1:\(port)/"), let view = tab.webView else { return }
            let start = Date()
            async let clicking = kit.call("click", ["selector": "#b", "timeout": 10])
            await t.sleep(1)
            guard let pid = view.value(forKey: "_webProcessIdentifier") as? Int32, pid > 1 else { t.check(false, "the page's process"); return }
            kill(pid, SIGKILL)
            let clicked = await clicking
            t.check(clicked.text.contains("page crashed"), "the reply says the page crashed", clicked.text)
            t.check(Date().timeIntervalSince(start) < 8, "before the timeout", "\(Date().timeIntervalSince(start)) s")
        },
        RegressionCase("14529a94 stale-title", "Agents were told the previous page's title", engine: .webkit) { t in
            let kit = AgentRegressionKit(t)
            guard let base = await kit.serve({ $0 == "/b" ? "<!doctype html><p>no title here" : "<!doctype html><title>Previous page</title>a" }),
                  let tab = await kit.open(url: base + "/a") else { return }
            t.check(await kit.call("list_tabs").text.contains("Previous page"), "the first page's title is listed")
            let went = await kit.call("navigate", ["url": base + "/b"])
            t.check(!went.error && went.text.contains("/b") && !went.text.contains("Previous page"), "navigate names the new page", went.text)
            let listed = await kit.call("list_tabs").rows.first { $0["id"] as? Int == kit.tools.number(tab) }
            t.check(listed != nil && listed?["title"] as? String != "Previous page", "list_tabs too", "\(listed ?? [:])")
        },
        RegressionCase("dec30 snapshot-focusable-wrapper", "A page inside a focusable box (every GitHub repository) was one cut-off line for agents") { t in
            let kit = AgentRegressionKit(t)
            let long = String(repeating: "Some words of a long text. ", count: 20)
            guard await kit.open("""
                <!doctype html><title>p</title><main><div tabindex=0 id=pane><h1>Repository</h1><a href=/file>README.md</a><button>Watch</button><p>\(long)last words</p></div>
                <div onclick="1" id=card>Small card</div><div tabindex=0 id=nested><span>Two</span> <b>parts</b></div></main>
                """) != nil else { return }
            let text = await kit.call("snapshot").text
            for part in ["heading \"Repository\"", "link \"README.md\"", "button \"Watch\""] { t.check(text.contains(part), "the snapshot has \(part)", text) }
            t.check(!text.contains("clickable \"Repository"), "the box doesn't repeat what it holds", text)
            t.check(text.contains("clickable \"Small card\"") && text.contains("clickable \"Two parts\""), "a small box is still one control", text)
            let clicking = await kit.call("snapshot", ["interactive_only": true]).text
            t.check(clicking.contains("README.md") && clicking.contains("Watch"), "with only the controls too", clicking)
        },
        RegressionCase("c2446b9a detached-hidden", "wait_for detached succeeded for an element that was only hidden") { t in
            let kit = AgentRegressionKit(t)
            guard let tab = await kit.open("<!doctype html><title>p</title><p id=x style='display:none'>x</p>") else { return }
            let hidden = await kit.call("wait_for", ["selector": "#x", "state": "detached", "timeout": 0.4])
            t.check(hidden.error, "a hidden element is still attached", hidden.text)
            _ = await t.js(tab, "document.getElementById('x').remove()")
            let gone = await kit.call("wait_for", ["selector": "#x", "state": "detached", "timeout": 2])
            t.check(!gone.error, "a removed one is detached", gone.text)
        },
        RegressionCase("c2446b9a revealed-password", "Snapshots showed a password once the page revealed it") { t in
            let kit = AgentRegressionKit(t)
            guard let tab = await kit.open("<!doctype html><title>p</title><label>Key <input id=k type=password></label><label>Two <input id=two name=password type=password></label>") else { return }
            // `two` is revealed before any agent call looks at the page, `k` after one.
            _ = await t.js(tab, "two.value = 'early-secret'; two.type = 'text'; k.value = 'late-secret'; 1")
            _ = await kit.call("snapshot")
            _ = await t.js(tab, "k.type = 'text'; 1")
            await t.sleep(0.1)
            for tool in ["snapshot", "get_text"] {
                let seen = await kit.call(tool)
                t.check(!seen.error && !seen.text.contains("-secret"), "\(tool) masks revealed passwords", seen.text)
            }
            let typed = await kit.call("type", ["selector": "#k", "text": "typed-secret"])
            t.check(!typed.error && !typed.text.contains("-secret"), "type doesn't echo it", typed.text)
        },
        RegressionCase("63761a26 own-pages-guard", "An agent's script could run in a kite:// page the tab went back to after the access check", engine: .webkit) { t in
            let window = t.window()
            @MainActor func run(_ tab: Tab) async -> String {
                guard let view = tab.webView else { return "no page" }
                return await withCheckedContinuation { done in
                    view.callAsyncJavaScript(AgentPageScript.call, arguments: ["op": "ping", "a": ["base": 1]], in: nil, in: AgentPageScript.world) {
                        switch $0 {
                        case .success: done.resume(returning: "ran")
                        case .failure(let error): done.resume(returning: (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? "\(error)")
                        }
                    }
                }
            }
            let port = await t.pages("<!doctype html><title>p</title>")
            guard let own = await t.tab("kite://about", in: window), let web = await t.tab("http://127.0.0.1:\(port)/", in: window) else { return }
            let refused = await run(own)
            t.check(refused.contains("off-limits"), "it refuses on Kite's own page", refused)
            t.equal(await run(web), "ran", "it runs on a web page")
        },
        RegressionCase("63761a26 untrusted-note", "Titles and addresses pages chose reached agents without the untrusted-data note") { t in
            let kit = AgentRegressionKit(t)
            guard let base = await kit.serve({ _ in "<!doctype html><title>p</title>" }), let agent = await kit.connect("Noted") else { return }
            let opened = await agent.call("new_tab", ["url": base + "/x"])
            kit.closeAfterwards(client: "Noted")
            t.check(!opened.error, "a tab", opened.text)
            for (tool, args) in [("list_tabs", [:]), ("history_search", [:]), ("bookmarks_list", [:]), ("reading_list", [:]),
                                 ("wait_for", ["url": "/x", "timeout": 2])] as [(String, [String: Any])] {
                let answer = await agent.call(tool, args)
                t.check(!answer.error && answer.last == AgentTools.untrustedNote, "\(tool) ends with the note", answer.last)
            }
        },
        RegressionCase("b5d84686 own-page-logs", "Messages of Kite's own pages were recorded for agents", engine: .webkit) { t in
            let kit = AgentRegressionKit(t)
            guard let tab = await kit.open("<!doctype html><title>p</title>"), let view = tab.webView else { return }
            _ = await kit.call("console_log")
            _ = await t.js(tab, "console.log('from the web page'); 1")
            t.check(await t.until(2) { AgentLogs.shared.console(view, clear: false).contains { $0.text == "from the web page" } }, "a web page's messages are recorded")
            guard let own = URL(string: "kite://about") else { return }
            tab.load(own)
            guard t.check(await t.until { tab.webView === view && view.url?.scheme == "kite" && !view.isLoading }, "the tab shows kite://about", "\(view.url?.absoluteString ?? "nothing"), same view \(tab.webView === view)") else { return }
            _ = await t.js(tab, "webkit.messageHandlers.kiteAgentLog.postMessage({k: 'c', l: 'log', t: 'from kite'}); console.log('from kite'); 1")
            await t.sleep(0.3)
            t.check(!AgentLogs.shared.console(view, clear: false).contains { $0.text.contains("from kite") }, "kite://about's aren't")
        },
        RegressionCase("63761a26 log-overflow", "A page could crash Kite by posting a huge pending count to the agent network log", engine: .webkit) { t in
            let kit = AgentRegressionKit(t)
            guard let tab = await kit.open("<!doctype html><title>p</title>"), let view = tab.webView else { return }
            _ = await kit.call("network_log")
            _ = await t.js(tab, "for (let i = 0; i < 3; i++) webkit.messageHandlers.kiteAgentLog.postMessage({k: 'p', d: 2 ** 62}); 1")
            t.check(await t.until(2) { AgentLogs.shared.pending(view) > 0 }, "the messages arrived")
            t.equal(AgentLogs.shared.pending(view), 3, "each counts as one request")
            let answer = await kit.call("wait_for_load", ["until": "networkidle", "timeout": 1])
            t.check(!answer.error, "wait_for_load still answers", answer.text)
        },
    ]

    // MARK: Clicks, uploads, arguments

    private static let input: [RegressionCase] = [
        RegressionCase("14529a94 click-by-text", "Clicking by text hit a partial match, or missed unlabeled checkboxes and shadow DOM") { t in
            let kit = AgentRegressionKit(t)
            let html = """
            <!doctype html><title>p</title><script>window.hits = []</script>
            <div role=dialog><p onmousedown="hits.push('exact')">Delete file</p><p>A long explanation of what deleting does, longer than the other label.</p></div>
            <p onmousedown="hits.push('partial')">Never delete files</p>
            <div><input type=checkbox id=box> Remember me</div>
            <div id=host></div>
            <script>host.attachShadow({mode: 'open'}).innerHTML = '<button>Inside the shadow</button>';
            host.shadowRoot.querySelector('button').onclick = () => hits.push('shadow')</script>
            """
            guard let tab = await kit.open(html) else { return }
            for text in ["Delete file", "Remember me", "Inside the shadow"] {
                let clicked = await kit.call("click", ["text": text, "timeout": 1])
                t.check(!clicked.error, "click “\(text)”", clicked.text)
            }
            t.equal(await t.js(tab, "hits.join()") as? String, "exact,shadow", "the exact match and the shadow button were clicked")
            t.equal(await t.js(tab, "box.checked") as? Bool, true, "the checkbox beside its text was ticked")
        },
        RegressionCase("deb708ae moving-target", "Clicks missed when the pointer's arrival moved the layout") { t in
            let kit = AgentRegressionKit(t)
            guard let tab = await kit.open("""
                <!doctype html><title>p</title><body style="margin:0"><button id=b style="position:absolute;left:40px;top:60px;width:120px;height:30px"
                onmouseover="this.style.top = '260px'" onclick="document.title = 'clicked'">Go</button>
                """) else { return }
            let clicked = await kit.call("click", ["selector": "#b", "timeout": 1])
            t.check(!clicked.error, "click", clicked.text)
            t.equal(await t.js(tab, "b.style.top") as? String, "260px", "the button moved when the pointer came")
            t.equal(await t.js(tab, "document.title") as? String, "clicked", "and was clicked where it went")
        },
        RegressionCase("deb708ae click-download", "A click that started a download waited for a page load until the timeout", engine: .webkit) { t in
            let kit = AgentRegressionKit(t)
            // The page itself never finishes loading: its picture has no answer.
            guard let (_, port) = await t.server({ path, _ in
                switch path {
                case "/file.bin": return .init(type: "application/octet-stream", body: Data("contents".utf8), headers: ["Content-Disposition": "attachment; filename=\"clicked.bin\""])
                case "/picture": return .init(delay: nil)
                default: return .init(body: Data("<!doctype html><title>p</title><a id=a href='/file.bin' download>file</a><img src='/picture'>".utf8))
                }
            }), let tab = await kit.open(url: "http://127.0.0.1:\(port)/", timeout: 0.5) else { return }
            kit.removeDownloadsAfterwards()
            t.check(tab.webView?.isLoading == true, "the page is still loading")
            let start = Date()
            let clicked = await kit.call("click", ["selector": "#a", "timeout": 6])
            t.check(clicked.text.contains("Download started"), "the reply names the download", clicked.text)
            t.check(Date().timeIntervalSince(start) < 5, "without waiting for a page", "\(Date().timeIntervalSince(start)) s")
        },
        RegressionCase("3476610f upload-check-stall", "upload_file froze Kite while the files were checked") { t in
            let kit = AgentRegressionKit(t)
            guard await kit.open("<!doctype html><title>p</title><input type=file id=f>") != nil else { return }
            // Many files that don't exist: a check that takes long, as one waiting for macOS's privacy prompt does.
            let paths = (0..<20_000).map { NSHomeDirectory() + "/kite-regression-missing/\($0).txt" }
            let start = Date()
            var answer = AgentRegressionKit.Answer()
            let stall = await kit.longestStall { answer = await kit.call("upload_file", ["selector": "#f", "paths": paths]) }
            let took = Date().timeIntervalSince(start)
            t.check(answer.error && answer.text.contains("Can't upload"), "the files are refused", String(answer.text.prefix(200)))
            t.check(took > 0.2, "the check takes a while", "\(took) s")
            t.check(stall < took / 2, "the main thread runs meanwhile", "stalled \(stall) of \(took) s")
        },
        RegressionCase("b5d84686 upload-limit", "A large upload was read whole, on the main thread, before the 50 MB limit was checked") { t in
            let kit = AgentRegressionKit(t)
            let window = t.window()
            let port = await t.pages("<!doctype html><title>p</title><div style='position:relative'><input type=file id=f><div style='position:absolute;inset:0;background:#fff'></div></div>")
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window) else { return }
            // Sparse: a gigabyte that takes no disk space. (upload_file takes files of the home folder only.)
            let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("kite-regression-\(UUID().uuidString).bin")
            t.afterwards { try? FileManager.default.removeItem(at: file) }
            guard FileManager.default.createFile(atPath: file.path, contents: nil), truncate(file.path, 1 << 30) == 0 else { t.check(false, "a sparse file"); return }
            let before = AgentRegressionKit.peakMemory()
            let answer = await kit.call("upload_file", ["tab": kit.tools.number(tab), "selector": "#f", "paths": [file.path]])
            t.check(answer.error && answer.text.contains("50 MB"), "the limit is reported", answer.text)
            t.check(AgentRegressionKit.peakMemory() - before < 200_000_000, "the file isn't read", "peak memory +\((AgentRegressionKit.peakMemory() - before) / 1_000_000) MB")
        },
        RegressionCase("e9393900 huge-numbers", "A huge or infinite number in a tool call could crash Kite") { t in
            let kit = AgentRegressionKit(t)
            for value in [1e300, -1e12, .infinity, .nan] as [Double] {
                let args = Args(["n": value])
                t.check(args.double("n") == nil && args.int("n") == nil, "\(value) isn't taken as a number")
            }
            t.check(Args(["n": "1e300"]).double("n") == nil && Args(["n": 12.0]).int("n") == 12, "nor as text; ordinary numbers are")
            guard await kit.open("<!doctype html><title>p</title><p style='height:5000px'>tall") != nil else { return }
            for (tool, args) in [("scroll", ["direction": "down", "amount": 1e300]), ("get_text", ["max_chars": -1e300]),
                                 ("get_text", ["tab": 1e300]), ("click", ["x": 1e300, "y": Double.infinity])] as [(String, [String: Any])] {
                _ = await kit.call(tool, args)
            }
            t.check(!(await kit.call("get_text")).error, "Kite goes on")
        },
    ]

    // MARK: Cookies, downloads, history, settings

    private static let data: [RegressionCase] = [
        RegressionCase("b5d84686 cookie-domain", "An agent could set a cookie for a site other than the given address") { t in
            let kit = AgentRegressionKit(t)
            guard let base = await kit.serve({ _ in "<!doctype html><title>p</title>" }), await kit.open(url: base + "/") != nil else { return }
            let foreign = await kit.call("set_cookie", ["url": "https://a.kite-regression.example/", "domain": "b.kite-regression.example", "name": "foreign", "value": "1"])
            t.check(foreign.error, "another site's domain is refused", foreign.text)
            t.check(!(await kit.call("get_cookies", ["url": "https://b.kite-regression.example/"])).text.contains("foreign"), "no cookie there")
            let parent = await kit.call("set_cookie", ["url": "https://a.kite-regression.example/", "domain": ".kite-regression.example", "name": "parent", "value": "1"])
            t.check(!parent.error, "its own parent domain works", parent.text)
            _ = await kit.call("delete_cookies", ["url": "https://a.kite-regression.example/"])
        },
        RegressionCase("c2446b9a cookie-expiry", "set_cookie dropped today's expiry times and made session cookies without saying so") { t in
            let kit = AgentRegressionKit(t)
            guard let base = await kit.serve({ _ in "<!doctype html><title>p</title>" }), await kit.open(url: base + "/") != nil else { return }
            let expires = Int(Date().timeIntervalSince1970) + 86_400
            let set = await kit.call("set_cookie", ["url": base, "name": "dated", "value": "1", "expires": expires])
            let row = await kit.call("get_cookies", ["url": base]).rows.first { $0["name"] as? String == "dated" }
            let stored = (row?["expires"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
            t.check(!set.error && stored.map { abs($0.timeIntervalSince1970 - Double(expires)) < 5 } == true, "the expiry is kept", "\(row ?? [:])")
            let soon = await kit.call("set_cookie", ["url": base, "name": "vague", "value": "1", "expires": "soon"])
            t.check(soon.error, "a date it can't read is an error", soon.text)
            _ = await kit.call("delete_cookies", ["url": base])
        },
        RegressionCase("b5d84686 cookies-unknown-tab", "get_cookies with a wrong tab id silently used the normal profile's cookies") { t in
            let kit = AgentRegressionKit(t)
            let answer = await kit.call("get_cookies", ["tab": 999_999, "url": "https://a.kite-regression.example/"])
            t.check(answer.error && answer.text.contains("999999"), "get_cookies: no such tab", answer.text)
            let deleted = await kit.call("delete_cookies", ["tab": 999_999, "url": "https://a.kite-regression.example/"])
            t.check(deleted.error && deleted.text.contains("999999"), "delete_cookies: no such tab", deleted.text)
        },
        RegressionCase("b5d84686 location-script-kept", "An emulated location outlived its tab, filed under an address the next tab could get") { t in
            let view = LocationTarget(frame: .zero, configuration: WKWebViewConfiguration())
            weak var first: WKUserContentController?
            // Kept alive meanwhile: none of the later controllers may get a closed tab's address.
            let later = (0..<120).map { _ in WKUserContentController() }
            var scripts: [WeakBox<WKUserScript>] = []
            autoreleasepool {
                for _ in 0..<20 {
                    let controller = WKUserContentController()
                    first = first ?? controller
                    view.controller = controller
                    _ = AgentTools.setGeolocation(view, (47.5, 19.0, 20))
                    if let script = controller.userScripts.last { scripts.append(WeakBox(script)) }
                    controller.removeAllUserScripts()
                }
                view.controller = later[0]
            }
            await t.sleep(0.1)
            t.check(scripts.count == 20 && first == nil, "twenty tabs with a location closed", "\(scripts.count) scripts")
            autoreleasepool { for controller in later { view.controller = controller; _ = AgentTools.setGeolocation(view, (1, 1, 20)) } }
            t.check(scripts.filter { $0.value != nil }.count <= 2, "their locations are forgotten", "\(scripts.filter { $0.value != nil }.count) kept")
            for controller in later { view.controller = controller; _ = AgentTools.setGeolocation(view, nil) }
            t.check(later.allSatisfy(\.userScripts.isEmpty), "a reset takes each tab's own away")
        },
        RegressionCase("c2446b9a private-download-id", "A download an agent started from its private tab had an id it couldn't use", engine: .webkit) { t in
            let kit = AgentRegressionKit(t)
            guard let (_, port) = await t.server({ path, _ in
                path == "/file.bin" ? .init(type: "application/octet-stream", body: Data("contents".utf8), headers: ["Content-Disposition": "attachment; filename=\"private.bin\""])
                                    : .init(body: Data("<!doctype html><title>p</title>".utf8))
            }) else { return }
            kit.removeDownloadsAfterwards()
            let opened = await kit.call("new_window", ["private": true, "url": "http://127.0.0.1:\(port)/"])
            guard let window = opened.json["window"] as? Int, let tab = (opened.json["tab"] as? [String: Any])?["id"] as? Int else { t.check(false, "a private window", opened.text); return }
            let started = await kit.call("download", ["tab": tab, "url": "http://127.0.0.1:\(port)/file.bin"])
            let id = started.text.range(of: #"\bd\d+\b"#, options: .regularExpression).map { String(started.text[$0]) }
            t.check(id != nil, "the reply has an id", started.text)
            let done = await kit.call("manage_download", ["id": id ?? "?", "action": "wait", "timeout": 5])
            t.check(done.json["state"] as? String == "done", "manage_download waits for it", done.text)
            _ = await kit.call("close_window", ["window": window])
        },
        RegressionCase("e9393900 users-private-downloads", "Agents could list the downloads of the user's private windows") { t in
            let kit = AgentRegressionKit(t)
            guard let (_, port) = await t.server({ path, _ in
                path == "/users-secret.bin" ? .init(type: "application/octet-stream", body: Data("contents".utf8), headers: ["Content-Disposition": "attachment; filename=\"users-secret.bin\""])
                                    : .init(body: Data("<!doctype html><title>p</title><a id=a href='/users-secret.bin'>file</a>".utf8))
            }) else { return }
            kit.removeDownloadsAfterwards()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: t.window(isPrivate: true)) else { return }
            _ = await t.js(tab, "document.getElementById('a').click(); 1")
            let there = await t.until { DownloadManager.shared.items.contains { $0.isPrivate && $0.sourceURL?.path == "/users-secret.bin" } }
            guard t.check(there, "the user's private window downloads a file") else { return }
            let listed = await kit.call("list_downloads")
            t.check(!listed.error && !listed.text.contains("users-secret"), "list_downloads leaves it out", listed.text)
            let latest = await kit.call("manage_download", ["action": "wait", "timeout": 0])
            t.check(!latest.text.contains("users-secret"), "manage_download too", latest.text)
        },
        RegressionCase("6d1d1d77 history-delete-failure", "history_delete reported success when nothing was deleted") { t in
            let kit = AgentRegressionKit(t)
            let page = "https://history.kite-regression.example/"
            HistoryStore.shared.recordVisit(url: URL(string: page)!, title: "Kept")
            await withCheckedContinuation { done in HistoryStore.shared.whenIdle { done.resume() } }
            var db: OpaquePointer?
            guard sqlite3_open(AppPaths.support.appendingPathComponent("History.sqlite").path, &db) == SQLITE_OK else { t.check(false, "the history file"); return }
            sqlite3_busy_timeout(db, 2000)
            t.afterwards { sqlite3_exec(db, "DROP TRIGGER IF EXISTS kept", nil, nil, nil); sqlite3_close(db) }
            let trigger = "CREATE TRIGGER kept BEFORE DELETE ON visits BEGIN SELECT RAISE(ABORT, 'kept'); END"
            guard t.check(sqlite3_exec(db, trigger, nil, nil, nil) == SQLITE_OK, "deleting fails from now on") else { return }
            let one = await kit.call("history_delete", ["url": page])
            t.check(one.error, "deleting a page reports the failure", one.text)
            let all = await kit.call("history_delete", ["all": true])
            t.check(all.error, "clearing everything too", all.text)
            t.check(await kit.call("history_search", ["query": "history.kite-regression"]).text.contains(page), "the visit is still there")
            sqlite3_exec(db, "DROP TRIGGER kept", nil, nil, nil)
            t.check(!(await kit.call("history_delete", ["url": page])).error, "a delete that works says so")
        },
        RegressionCase("b5d84686 protected-settings", "Agents could change automatic updates, beta updates and password settings") { t in
            let kit = AgentRegressionKit(t)
            _ = PasswordSettings.privateAutofill   // registers the passwords.* settings
            for key in ["automaticallyUpdates", "betaUpdates", "passwords.privateAutofill", "passwords.offerToSave"] {
                let old = UserDefaults.standard.object(forKey: key) as? Bool ?? false
                t.afterwards { if UserDefaults.standard.object(forKey: key) as? Bool ?? false != old { UserDefaults.standard.removeObject(forKey: key) } }
                let answer = await kit.call("settings_set", ["key": key, "value": !old])
                t.check(answer.error && answer.text.contains("only be changed by the user") && UserDefaults.standard.object(forKey: key) as? Bool ?? false == old,
                        "\(key) stays the user's", answer.text)
            }
        },
        RegressionCase("e9393900 non-web-addresses", "download and bookmarks_add accepted addresses that aren't web pages") { t in
            let kit = AgentRegressionKit(t)
            guard await kit.open("<!doctype html><title>p</title>") != nil else { return }
            kit.removeDownloadsAfterwards()
            let downloads = DownloadManager.shared.items.count
            for address in ["file:///etc/hosts", "kite://settings"] {
                let url = URL(string: address)!
                t.afterwards { if let node = BookmarkStore.shared.node(for: url) { BookmarkStore.shared.remove(node) } }
                let download = await kit.call("download", ["url": address])
                t.check(download.error && DownloadManager.shared.items.count == downloads, "download refuses \(address)", download.text)
                let bookmark = await kit.call("bookmarks_add", ["url": address, "title": "x"])
                t.check(bookmark.error && BookmarkStore.shared.node(for: url) == nil, "bookmarks_add refuses \(address)", bookmark.text)
            }
        },
        RegressionCase("8f0bf5d2 ungroup-agent-group", "Ungrouping an agent's group put its tabs into the user's saved session") { t in
            let kit = AgentRegressionKit(t)
            _ = t.window()
            Preferences.shared.agentTabsVisible = true
            t.afterwards { Preferences.shared.agentTabsVisible = false; UserDefaults.standard.removeObject(forKey: "agentTabsVisible") }
            guard let base = await kit.serve({ _ in "<!doctype html><title>p</title>" }), let tab = await kit.open(url: base + "/agents-own") else { return }
            guard let model = tab.owner, let group = model.groups.first(where: { $0.agentClient == kit.client }) else { t.check(false, "the agent's group in the user's window"); return }
            t.afterwards { model.close(tab) }
            model.ungroup(group)
            t.check(model.groups.contains { $0 === group } && model.agentTabs(of: kit.client).count == 1, "the group stays")
            t.check(!model.record.allTabs.contains { $0.url?.path == "/agents-own" }, "its tab isn't in the session")
        },
    ]

    // MARK: Approval, sessions, saved logins

    private static let access: [RegressionCase] = [
        RegressionCase("6d1d1d77 off-during-connection", "The agent API switched off while a client connected still let it in") { t in
            let kit = AgentRegressionKit(t)
            kit.allowServer(port: 23_851)
            Preferences.shared.agentAPIEnabled = true
            AgentServer.shared.start()
            guard t.check(await t.until { AgentRegressionKit.serverPort != 0 }, "the server runs") else { return }
            @MainActor func connected(_ name: String) -> Bool { AgentHub.shared.sessions.values.contains { $0.client == name } }
            t.afterwards { AgentHub.shared.endAllSessions() }
            kit.sendHello("In time", port: AgentRegressionKit.serverPort)
            guard t.check(await t.until { connected("In time") }, "a client connects while it is on") else { return }
            kit.sendHello("Too late", port: AgentRegressionKit.serverPort)
            // The server takes the request while the main thread is busy; the switch comes before the hub's turn.
            Thread.sleep(forTimeInterval: 0.4)
            Preferences.shared.agentAPIEnabled = false
            AgentServer.shared.start()
            AgentHub.shared.endAllSessions()
            await t.sleep(0.4)
            t.check(!connected("Too late") && AgentHub.shared.sessions.isEmpty, "one that comes as it is switched off doesn't")
        },
        RegressionCase("e9393900 approval-limits", "Approval prompts defaulted to Allow and could be repeated without limit") { t in
            let kit = AgentRegressionKit(t), hub = AgentHub(), prompts = kit.recordPrompts()
            hub.stopAll()   // connections ask from now on; a background run answers Don't Allow by itself
            for n in 1...6 {
                let reply = await AgentRegressionKit.hello(hub, "Flood \(n)")
                t.check(reply.session == nil && reply.answer.code == -32001, "client \(n) isn't let in", reply.answer.text)
            }
            t.equal(prompts.alerts.count, 3, "at most three prompts a minute")
            guard let alert = prompts.alerts.first else { return }
            alert.layout()
            t.check(alert.buttons.first?.title == "Don’t Allow" && alert.buttons.first?.keyEquivalent == "\r", "Return means Don't Allow", "\(alert.buttons.map { [$0.title, $0.keyEquivalent] })")
            t.check(alert.buttons.count == 2 && alert.buttons[1].keyEquivalent.isEmpty, "no key allows")
        },
        RegressionCase("c2446b9a stop-ends-batch", "After Stop, the rest of an agent's batch and its running call went on") { t in
            let kit = AgentRegressionKit(t)
            guard let base = await kit.serve({ _ in "<!doctype html><title>p</title>" }), let agent = await kit.connect("Stopped") else { return }
            kit.closeAfterwards(client: "Stopped")
            let opened = await agent.call("new_tab", ["url": base + "/"])
            t.check(!opened.error, "a tab", opened.text)
            let page = URL(string: "https://batch.kite-regression.example/")!
            t.afterwards { if let node = BookmarkStore.shared.node(for: page) { BookmarkStore.shared.remove(node) } }
            async let batch = agent.batch([
                ("wait_for", ["selector": "#never", "timeout": 0.8]),
                ("bookmarks_add", ["url": page.absoluteString, "title": "x"]),
                ("list_windows", [:]),
            ])
            await t.sleep(0.2)
            agent.hub.stopAll()
            let answers = await batch
            t.equal(answers.map(\.code), [-32001, -32001, -32001], "every call says it was stopped")
            t.check(BookmarkStore.shared.node(for: page) == nil, "the rest of the batch did nothing")
        },
        RegressionCase("63761a26 session-table", "An agent inventing session ids made Kite's session table grow without limit") { t in
            let hub = AgentHub()
            t.afterwards { hub.endAllSessions() }
            let first = String(format: "%032x", 1)
            for n in 1...40 {
                let reply = await AgentRegressionKit.post(hub, ["jsonrpc": "2.0", "id": 1, "method": "ping"] as [String: Any], session: String(format: "%032x", n))
                if reply.status != 200 { t.check(false, "session \(n) is adopted", "\(reply.status)"); return }
            }
            t.check(hub.sessions.count == 32 && hub.sessions[first] == nil, "the oldest make room", "\(hub.sessions.count) sessions")
        },
        RegressionCase("c2446b9a login-bypassed-certificate", "fill_saved_login filled a password on a site whose bad certificate was bypassed") { t in
            let kit = AgentRegressionKit(t)
            guard let base = await kit.serve({ _ in "<!doctype html><title>p</title><form><input name=user><input type=password id=pw></form>" }),
                  let tab = await kit.open(url: base + "/"), await kit.saveLogin(base) else { return }
            CertificateExceptions.allow(host: "127.0.0.1", fingerprint: Data([1]), isPrivate: false)
            t.afterwards { CertificateExceptions.reset() }
            let refused = await kit.call("fill_saved_login")
            t.check(refused.error && refused.text.contains("certificate"), "it refuses", refused.text)
            t.equal(await t.js(tab, "pw.value") as? String, "", "the field stays empty")
        },
        RegressionCase("d12373ff background-activation", "Kite working in the background for agents took the keyboard when it opened an alert") { t in
            let window = t.window()
            let before = KiteApplication.droppedActivations
            NSApp.activate(ignoringOtherApps: true)
            t.check(KiteApplication.droppedActivations > before, "a background Kite's activation is refused")
            guard let sheetParent = window.window else { t.check(false, "a window"); return }
            let alert = NSAlert()
            alert.messageText = "Background"
            alert.beginSheetModal(for: sheetParent) { _ in }
            await t.sleep(0.2)
            t.check(!NSApp.isActive, "nor does an alert bring it forward")
            if sheetParent.attachedSheet != nil { sheetParent.endSheet(alert.window) }
        },
    ]

    // MARK: The server and other apps

    private static let server: [RegressionCase] = [
        RegressionCase("6d1d1d77 token-save-failure", "Reset access that couldn't save the new token left the old one valid without saying so") { t in
            let kit = AgentRegressionKit(t)
            kit.allowServer(port: 23_811)
            Preferences.shared.agentAPIEnabled = true
            AgentServer.shared.start()
            guard t.check(await t.until { AgentRegressionKit.serverPort != 0 }, "the server runs") else { return }
            // A folder where the new agent.json is written first: the save fails.
            let blocker = AppPaths.support.appendingPathComponent(".agent.json.\(getpid())")
            try? FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
            t.afterwards { try? FileManager.default.removeItem(at: blocker) }
            t.check(!AgentServer.shared.rotateToken(), "the failure is reported")
            t.check(await t.until(2) { AgentRegressionKit.serverPort == 0 } && !Preferences.shared.agentAPIEnabled, "the old token opens nothing")
        },
        RegressionCase("6d1d1d77 off-while-starting", "Switching the agent API off while it started left the server running") { t in
            let kit = AgentRegressionKit(t)
            kit.allowServer(port: 23_831)
            kit.occupyPorts(23_831...23_839)   // the server tries each before it finds a free one
            for _ in 0..<5 {
                Preferences.shared.agentAPIEnabled = true
                AgentServer.shared.start()
                Preferences.shared.agentAPIEnabled = false
                AgentServer.shared.start()
                await t.sleep(0.25)
                if !t.check(AgentRegressionKit.serverPort == 0, "the server stays off", "port \(AgentRegressionKit.serverPort)") { return }
            }
            Preferences.shared.agentAPIEnabled = true
            AgentServer.shared.start()
            t.check(await t.until { AgentRegressionKit.serverPort != 0 }, "and starts when it is on")
        },
        RegressionCase("e9393900 last-port", "A port setting near 65535 crashed Kite when the next ports were tried") { t in
            let kit = AgentRegressionKit(t)
            kit.allowServer(port: 65_535)
            Preferences.shared.agentAPIEnabled = true
            AgentServer.shared.start()
            t.check(await t.until { AgentRegressionKit.serverPort != 0 }, "the server runs on some port")
        },
        RegressionCase("d199831c setup-scope", "The setup command added Kite to one project only") { t in
            t.check(AgentServer.setupCommand.hasPrefix("claude mcp add --scope user kite "), "Settings' command", AgentServer.setupCommand)
            let commands = AgentGuide.text.components(separatedBy: "\n").filter { $0.contains("claude mcp add") }
            t.check(!commands.isEmpty && commands.allSatisfy { $0.contains("claude mcp add --scope user kite ") }, "the agents' guide", "\(commands)")
        },
        RegressionCase("343e8a6b link-to-users-kite", "A link from another app opened out of sight in a hidden test Kite", engine: .webkit, timeout: 40) { t in
            if LaunchArguments.string("KiteLinkTargetDir") != nil {   // the second Kite this case starts, below
                guard let link = LaunchArguments.string("KiteRegressionPort").flatMap({ URL(string: "http://127.0.0.1:\($0)/log-in") }) else { t.check(false, "a link"); return }
                Profiles.launchUptime = 0   // not a link this Kite was launched with
                t.app.application(NSApp, open: [link])
                await t.sleep(1)
                t.check(!t.app.windows.contains { $0.model.allTabs.contains { $0.url == link } }, "the link doesn't open here")
                return
            }
            let port = await t.pages("<!doctype html><title>Log in</title>")
            // This Kite is the user's; the hidden test Kite macOS hands the link to is another one.
            guard let binary = Bundle.main.executableURL, let own = LaunchArguments.string("KiteDataDir"),
                  let link = URL(string: "http://127.0.0.1:\(port)/log-in") else { t.check(false, "a data folder"); return }
            _ = t.window()
            let other = Process()
            other.executableURL = binary
            other.arguments = ["-KiteBackground", "YES", "-KiteDataDir", t.folder().path, "-restoreSession", "NO", "-agentAPIEnabled", "NO",
                               "-KitePasswordStore", "memory", "-KiteMuteAll", "YES", "-KiteLinkTargetDir", own, "-KiteRegressionPort", "\(port)",
                               "-KiteRegressionSelfTest", "agent", "-KiteRegressionCase", "343e8a6b link-to-users-kite"]
            other.standardOutput = FileHandle.nullDevice
            other.standardError = FileHandle.nullDevice
            guard (try? other.run()) != nil else { t.check(false, "a second Kite"); return }
            t.afterwards { if other.isRunning { kill(other.processIdentifier, SIGKILL) } }
            t.check(await t.until(25) { t.app.windows.contains { $0.model.allTabs.contains { $0.url == link } } || !other.isRunning }, "the other Kite answers")
            t.check(t.app.windows.contains { $0.model.allTabs.contains { $0.url == link } }, "the link opens in the user's Kite")
            t.check(await t.until(10) { !other.isRunning } && other.terminationStatus == 0, "and not in the other one")
        },
    ]
}

/// A web view whose user content controller the case picks: many tabs' worth without their processes.
private final class LocationTarget: WKWebView {
    var controller = WKUserContentController()
    override var configuration: WKWebViewConfiguration {
        let configuration = super.configuration
        configuration.userContentController = controller
        return configuration
    }
}
#endif
