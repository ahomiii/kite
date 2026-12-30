#if DEBUG
import AppKit
import WebKit

/// The password manager on real pages from a loopback server (docs/passwords.md): what is filled on load and
/// what never is, when the list of saved logins opens and takes a click, and saving, updating, never saving
/// and private windows. Run invisibly (debug app bundle, own data dir):
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -KiteMuteAll YES -KitePasswordTest YES -KitePasswordStore memory -KitePasswordSelfTest YES
/// Prints "PASSWORD SELFTEST: n passed, m failed" and quits. Memory store only: saving in a background run
/// is off otherwise (PasswordManager.savesHere), and release builds have neither.
@MainActor
enum PasswordSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        // `-KitePasswordMigrationSelfTest YES` (with -KitePasswordTest YES): PasswordTesting.start runs its checks
        // and quits. It starts with the first page's scripts; a run that opens no page starts it here.
        if AppDelegate.isTestBackground, LaunchArguments.bool("KitePasswordMigrationSelfTest") { PasswordManager.shared.startForTests() }
        guard AppDelegate.isTestBackground, LaunchArguments.bool("KitePasswordSelfTest") else { return }
        guard PasswordStore.shared.isMemory else { print("PASSWORD SELFTEST: needs -KitePasswordStore memory"); exit(2) }
        SessionStore.shared.windowsProvider = nil
        let runner = Runner(app)
        DispatchQueue.main.asyncAfter(deadline: .now() + 240) { MainActor.assumeIsolated { runner.check(false, "timed out"); runner.finish() } }
        Task { @MainActor in await runner.run(); runner.finish() }
    }

    nonisolated private static let fields = "<form action='/done'><input name=u autocomplete=username><input name=p type=password><button>Sign in</button></form>"

    /// Forms the user can't see when the page loads (and won't): never filled.
    nonisolated private static let hidden: [(String, String)] = [
        ("off-left", "<div style='position:absolute;left:-9999px'>\(fields)</div>"),
        ("off-right", "<style>body{overflow-x:hidden}</style><div style='position:absolute;left:9999px'>\(fields)</div>"),
        ("off-top", "<div style='position:absolute;top:-9999px'>\(fields)</div>"),
        ("off-below-locked", "<style>body{overflow:hidden}</style><div style='position:absolute;top:9999px'>\(fields)</div>"),
        ("fixed-below", "<div style='position:fixed;top:200vh'>\(fields)</div>"),
        ("moved-away", "<div style='transform:translateX(-5000px)'>\(fields)</div>"),
        ("transparent-field", "<style>input{opacity:0}</style>\(fields)"),
        ("transparent-ancestor", "<div style='opacity:0'><section>\(fields)</section></div>"),
        ("nearly-transparent", "<div style='opacity:.2'><div style='opacity:.2'>\(fields)</div></div>"),
        ("transparent-in-closed-shadow", "<div id=host>\(fields)</div><script>host.attachShadow({mode:'closed'}).innerHTML='<div style=\"opacity:0\"><slot></slot></div>'</script>"),
        ("clipped-by-ancestor", "<div style='overflow:hidden;height:0'>\(fields)</div>"),
        ("clipped-scrolled-out", "<div style='overflow:auto;height:200px;width:300px;position:relative'><div style='position:absolute;left:-3000px'>\(fields)</div></div>"),
        ("clip-path", "<div style='clip-path:inset(50%)'>\(fields)</div>"),
        ("clip-rect", "<div style='position:absolute;clip:rect(0,0,0,0)'>\(fields)</div>"),
        ("tiny", "<style>input{width:3px!important;height:3px!important;padding:0;border:0}</style>\(fields)"),
        ("scaled-to-nothing", "<div style='transform:scale(.001)'>\(fields)</div>"),
        ("display-none", "<div style='display:none'>\(fields)</div>"),
        ("seen-decoy", "<form><input name=u autocomplete=username><input name=decoy type=password><input name=p type=password autocomplete=current-password style='position:absolute;left:-9999px'></form>"),
    ]

    /// Ordinary sign-in pages: filled as before.
    nonisolated private static let shown: [(String, String)] = [
        ("plain", fields),
        ("below-the-fold", "<div style='height:3000px'></div>\(fields)"),
        ("fixed-dialog", "<div style='overflow:hidden;height:0'><div style='position:fixed;inset:0;display:grid;place-items:center'>\(fields)</div></div>"),
        ("absolute-in-clipped", "<div style='overflow:hidden;height:0'><div style='position:absolute;top:100px'>\(fields)</div></div>"),
        ("inner-scroller", "<style>html,body{height:100%;margin:0;overflow:hidden}</style><main style='height:100%;overflow:auto'><div style='height:2500px'></div>\(fields)</main>"),
        ("fades-in", "<style>@keyframes f{from{opacity:0}to{opacity:1}}main{animation:f .6s .3s both}</style><main>\(fields)</main>"),
        ("slides-in", "<div id=s style='transform:translateX(-2000px);transition:transform .3s'>\(fields)</div><script>setTimeout(()=>s.style.transform='none',500)</script>"),
        ("opens-later", "<div id=s style='overflow:hidden;height:0'>\(fields)</div><script>setTimeout(()=>s.style.height='auto',900)</script>"),
        ("added-later", "<div id=s></div><script>setTimeout(()=>s.innerHTML=`\(fields)`,500)</script>"),
    ]

    @MainActor final class Runner {
        let app: AppDelegate
        var passed = 0, failed = 0
        var tab: Tab!
        var controller: BrowserWindowController!
        var base = ""
        let store = PasswordStore.shared
        init(_ app: AppDelegate) { self.app = app }

        func check(_ ok: Bool, _ name: String) { if ok { passed += 1 } else { failed += 1 }; print("  \(ok ? "ok  " : "FAIL") \(name)"); fflush(stdout) }
        func finish() { print("PASSWORD SELFTEST: \(passed) passed, \(failed) failed"); fflush(stdout); exit(failed == 0 ? 0 : 1) }
        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        func poll(_ timeout: Double = 4, _ condition: () async -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if await condition() { return true }; await sleep(0.05) }
            return await condition()
        }
        func js(_ script: String) async -> String {
            let value = try? await tab.webView?.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
            return value.flatMap { $0 }.map { "\($0)" } ?? ""
        }
        func password() async -> String { await js("return document.querySelector('[name=p]').value") }
        func open(_ path: String) async {
            PasswordUI.hideDropdown()
            let url = URL(string: base + path)!
            tab.load(url)
            _ = await poll(8) { tab.webView?.url == url && tab.webView?.isLoading == false }
        }
        func saved(_ username: String) async -> String? {
            guard let origin = SiteOrigin(string: base), let login = store.logins.first(where: { $0.origin == origin && $0.username == username }) else { return nil }
            return await withCheckedContinuation { done in store.password(for: login) { done.resume(returning: $0) } }
        }
        func put(_ entries: [(String, String)]) async {
            await clear()
            let origin = SiteOrigin(string: base)!
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                store.save(entries.map { (Login(origin: origin, username: $0.0), $0.1) }) { _ in done.resume() }
            }
        }
        func clear() async {
            for login in store.logins { store.delete(login) }
            _ = await poll(2) { store.logins.isEmpty }
        }

        func run() async {
            let pages = Dictionary(uniqueKeysWithValues: (PasswordSelfTest.hidden + PasswordSelfTest.shown).map { ("/" + $0.0, $0.1) })
            guard let server = try? SelfTestHTTPServer(route: { path in
                let page = path.split(separator: "?").first.map(String.init) ?? path
                let body: String
                switch page {
                case "/change": body = "<form action='/done'><input type=password name=old autocomplete=current-password><input type=password name=n autocomplete=new-password><input type=password name=c autocomplete=new-password><button>Change</button></form>"
                case "/done": body = "Welcome"
                case "/list": body = "<button id=away style='position:absolute;left:500px;top:300px'>x</button><label for=p1 id=lab style='position:absolute;left:20px;top:300px'>Password</label><form><input name=u autocomplete=username style='position:absolute;left:20px;top:40px'><input id=p1 name=p type=password style='position:absolute;left:20px;top:120px'></form>"
                default: body = pages[page] ?? ""
                }
                return .init(body: Data(("<!doctype html><meta charset=utf-8><style>input{width:200px;height:24px}</style>" + body).utf8))
            }) else { check(false, "server"); return }
            base = "http://127.0.0.1:\(await server.start())"
            controller = app.windows.first { !$0.model.isPrivate } ?? app.openWindow(model: BrowserModel(isPrivate: false))
            tab = controller.model.newTab(url: URL(string: base + "/done"))
            controller.showSelectedTab()
            await fillOnLoad()
            await list()
            await saving()
            await privateWindow()
        }

        // MARK: Fill on load

        func fillOnLoad() async {
            await put([("alice", "Seeded-1")])
            for (name, _) in PasswordSelfTest.shown {
                await open("/" + name)
                let filled = await poll(5) { await password() == "Seeded-1" }
                check(filled, "filled on load: \(name) (\(await js("return document.querySelector('[name=u]').value")))")
            }
            // Together: each has its own web page, and all get the time the retries of the shown ones need.
            for (name, _) in PasswordSelfTest.hidden {
                await open("/" + name)
                let filled = await poll(1.6) { await js("return [...document.querySelectorAll('input[type=password]')].map((e) => e.value).join('')") != "" }
                check(!filled, "never filled on load: \(name)")
            }
        }

        // MARK: The list of saved logins

        private func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            let view = tab.webView!
            return view.convert(NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y), to: nil)
        }
        /// The user's click and keys. A Chromium tab's page doesn't take NSEvents sent to its view: DevTools' input
        /// events there (trusted, as the user's are).
        func press(_ x: CGFloat, _ y: CGFloat) async {
            controller.window?.makeFirstResponder(tab.webView)
            guard let chromium = tab.webView as? ChromiumWebView else { AgentInput.click(tab.webView!, at: point(x, y)); return }
            for type in ["mousePressed", "mouseReleased"] {
                _ = try? await chromium.devTools("Input.dispatchMouseEvent", ["type": type, "x": Double(x), "y": Double(y), "button": "left", "clickCount": 1])
            }
        }
        func key(_ name: String) async {
            guard let chromium = tab.webView as? ChromiumWebView else { AgentInput.press(tab.webView!, AgentInput.named[name]!); return }
            let keys: [String: (key: String, code: Int, text: String)] = ["tab": ("Tab", 9, ""), "arrowdown": ("ArrowDown", 40, ""), "enter": ("Enter", 13, "\r")]
            guard let k = keys[name] else { return }
            var down: [String: Any] = ["type": k.text.isEmpty ? "rawKeyDown" : "keyDown", "key": k.key, "code": k.key, "windowsVirtualKeyCode": k.code]
            if !k.text.isEmpty { down["text"] = k.text }
            _ = try? await chromium.devTools("Input.dispatchKeyEvent", down)
            _ = try? await chromium.devTools("Input.dispatchKeyEvent", ["type": "keyUp", "key": k.key, "code": k.key, "windowsVirtualKeyCode": k.code])
        }
        func listShown(_ timeout: Double = 1.2) async -> Bool { await poll(timeout) { PasswordUI.isDropdownShown } }
        func reset() async { PasswordUI.hideDropdown(); _ = await js("document.activeElement.blur(); return 1"); await sleep(1.1) }

        /// A click on the list's first row: press and release, as AppKit delivers them.
        func clickFirstRow() {
            guard let panel = PasswordUI.dropdownPanel, let root = panel.contentView else { return }
            let y = root.isFlipped ? root.bounds.height - 20 : 20, at = NSPoint(x: 60, y: root.isFlipped ? y : root.bounds.height - y)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
                      let row = root.hitTest(at) else { continue }
                if type == .leftMouseDown { row.mouseDown(with: event) } else { row.mouseUp(with: event) }
            }
        }

        func list() async {
            await put([("alice", "Seeded-1"), ("bob", "Seeded-2")])   // two: nothing is filled by itself
            await open("/list")
            await sleep(0.5)
            let view = tab.webView!
            // The page's own focus(), as a page script and as the event alone.
            controller.window?.makeFirstResponder(view)
            _ = await js("const e = document.querySelector('#p1'); e.focus(); e.dispatchEvent(new FocusEvent('focusin', { bubbles: true, composed: true })); return 1")
            check(await !listShown(), "a page's focus() doesn't open the saved logins")
            _ = await js("const e = document.querySelector('#p1'); e.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, composed: true })); e.blur(); e.focus(); return 1")
            check(await !listShown(), "nor with a mouse event the page made up")
            _ = await js("document.querySelector('#away').addEventListener('mousedown', (ev) => { ev.preventDefault(); document.querySelector('#p1').focus(); }); return 1")
            await reset()
            await press(505, 305)
            check(await !listShown(), "nor when the user pressed something else and the page moved the focus")

            // The user's: a press on the field, on its label, on the focused field, Tab and the arrow keys.
            await reset()
            await press(60, 130)
            check(await listShown(), "a press on the field opens them")
            PasswordUI.hideDropdown()
            await sleep(0.2)
            await press(60, 130)
            check(await listShown(), "also when the field has the focus already")
            await reset()
            await press(30, 305)
            check(await listShown(), "a press on its label opens them")
            await reset()
            _ = await js("document.querySelector('[name=u]').focus(); return 1")
            check(await !listShown(0.6), "(the page focuses the username: still closed)")
            await key("tab")
            check(await listShown(), "Tab into the field opens them")
            PasswordUI.hideDropdown()
            await sleep(1.2)
            await key("arrowdown")
            check(await listShown(), "the down arrow in the field opens them")
            await sleep(PasswordUI.earlyInput + 0.1)
            await key("arrowdown")
            await sleep(0.2)
            await key("enter")
            let first = await poll(2) { await password().hasPrefix("Seeded") }
            check(first, "and the arrow keys and Enter pick one (\(await js("return document.querySelector('[name=u]').value")))")

            // Too soon after it appeared or moved.
            await open("/list")
            await sleep(0.4)
            await press(60, 130)
            _ = await listShown()
            clickFirstRow()
            await sleep(0.3)
            check(await password() == "" && PasswordUI.isDropdownShown, "a click right after the list appears is ignored")
            await key("arrowdown")
            await sleep(0.02)
            await key("enter")
            await sleep(0.1)
            check(await password() == "", "and so is Enter")
            await sleep(PasswordUI.earlyInput)
            if let window = controller.window { window.setFrameOrigin(NSPoint(x: window.frame.minX + 7, y: window.frame.minY)) }
            clickFirstRow()
            await sleep(0.3)
            check(await password() == "" && PasswordUI.isDropdownShown, "also right after it moved")
            await sleep(PasswordUI.earlyInput)
            clickFirstRow()
            let picked = await poll(2) { await password().hasPrefix("Seeded") }
            check(picked && !PasswordUI.isDropdownShown, "a moment later the click fills the login")
        }

        // MARK: Saving

        /// Types into the form like a user would leave it, and sends it.
        func submit(_ values: [String: String]) async {
            PasswordUI.prompt?.close()
            let script = values.map { "document.querySelector('[name=\($0)]').value = '\($1)';" }.joined()
            _ = await js(script + "document.querySelector('button').click(); return 1")
        }
        func bubble(_ timeout: Double = 4) async -> Bool { await poll(timeout) { PasswordUI.prompt != nil } }
        func mode() -> PasswordSaveRequest.Mode? { PasswordManager.shared.offer(for: tab)?.mode }
        func answer(_ action: String) { PasswordUI.prompt?.perform(NSSelectorFromString(action)) }

        func saving() async {
            await clear()
            await open("/plain")
            await submit(["u": "carol", "p": "First-1"])
            let asked = await bubble()
            check(asked && mode() == .save, "signing in with a new login offers to save it")
            check(store.logins.isEmpty, "nothing is saved before the answer")
            answer("save")
            let kept = await poll { await saved("carol") == "First-1" }
            check(kept && PasswordUI.prompt == nil, "Save keeps it")

            await open("/plain")
            _ = await poll { await password() == "First-1" }
            await submit([:])
            check(await !bubble(1.5), "signing in with the saved login asks nothing")

            await open("/plain")
            _ = await poll { await password() == "First-1" }
            await submit(["p": "Second-2"])
            let update = await bubble()
            check(update && mode() == .update, "another password for it offers to update")
            answer("dismiss")
            await sleep(0.3)
            check(await saved("carol") == "First-1", "Not now keeps the old one")
            await open("/change")
            await submit(["old": "First-1", "n": "Third-3", "c": "Third-3"])
            let change = await bubble()
            check(change && mode() == .update, "a change-password form offers to update")
            answer("save")
            check(await poll { await saved("carol") == "Third-3" } && store.logins.count == 1, "Update replaces the password, without a second login")

            await open("/plain")
            await submit(["u": "dave", "p": "Other-4"])
            _ = await bubble()
            answer("never")
            let origin = SiteOrigin(string: base)!
            check(store.isNeverSaved(origin) && store.logins.count == 1, "Never saves nothing and remembers the site")
            await open("/plain")
            await submit(["u": "dave", "p": "Other-5"])
            check(await !bubble(1.5) && store.logins.count == 1, "and the site isn't asked about again")
            store.setNeverSave(origin.string, false)
        }

        // MARK: Private windows

        func privateWindow() async {
            await put([("alice", "Seeded-1")])
            let normal = (controller, tab)
            controller = app.openWindow(model: BrowserModel(isPrivate: true))
            tab = controller.model.newTab(url: URL(string: base + "/plain"))
            controller.showSelectedTab()
            check(await poll(6) { await password() == "Seeded-1" }, "a private window fills a saved login")
            await submit(["u": "eve", "p": "Secret-9"])
            let asked = await bubble(1.5)
            check(!asked && mode() == nil && store.logins.map(\.username) == ["alice"], "but never offers to save one")
            await open("/plain")
            _ = await poll { await password() == "Seeded-1" }
            await submit(["p": "Secret-10"])
            check(await !bubble(1.5), "nor to update one")
            check(await saved("alice") == "Seeded-1", "and changes nothing")
            controller.close()
            (controller, tab) = (normal.0!, normal.1!)
        }
    }
}
#endif
