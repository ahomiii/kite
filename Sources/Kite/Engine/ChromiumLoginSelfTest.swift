#if DEBUG
import AppKit
import LoginSyncKit
import WebKit

/// Debug-only checks of logins on Chromium tabs (docs/chromium-engine.md, "Logins"), on pages from its own loopback
/// server: the engine's own password manager and autofill off, Kite's password manager filling and offering to save,
/// address autofill (its dropdown under a field, the fill, a field in another site's frame), LoginSync's storage
/// reports, passkeys (refused while the relay is off, the relay's script and handler when on), and
/// EngineLoginMigration both ways, incremental, with private windows left out. Run with scripts/chromium-test.sh:
///
///   scripts/chromium-test.sh -KitePasswordTest YES -KiteChromiumLoginSelfTest YES
///
/// Prints "CHROMIUM LOGIN SELFTEST: n passed, m failed" and quits.
@MainActor
enum ChromiumLoginSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isTestBackground, LaunchArguments.bool("KiteChromiumLoginSelfTest") else { return }
        guard PasswordStore.shared.isMemory else { print("CHROMIUM LOGIN SELFTEST: needs -KitePasswordStore memory"); exit(2) }
        SessionStore.shared.windowsProvider = nil
        let runner = Runner(app)
        DispatchQueue.main.asyncAfter(deadline: .now() + 200) { MainActor.assumeIsolated { runner.check(false, "timed out"); runner.finish() } }
        Task { @MainActor in await runner.run(); runner.finish() }
    }

    @MainActor final class Runner {
        let app: AppDelegate
        var passed = 0, failed = 0
        var base = "", other = ""
        var controller: BrowserWindowController!
        var tab: Tab!
        var view: ChromiumWebView? { tab.webView as? ChromiumWebView }
        init(_ app: AppDelegate) { self.app = app }

        func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if ok { passed += 1 } else { failed += 1 }
            print("  \(ok ? "ok  " : "FAIL") \(name)\(ok ? "" : " " + detail())")
            fflush(stdout)
        }
        func note(_ text: String) { print("  note \(text)"); fflush(stdout) }
        func finish() { print("CHROMIUM LOGIN SELFTEST: \(passed) passed, \(failed) failed"); fflush(stdout); exit(failed == 0 ? 0 : 1) }
        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        func poll(_ timeout: Double = 4, _ condition: () async -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if await condition() { return true }; await sleep(0.05) }
            return await condition()
        }
        /// Page world (DevTools).
        func js(_ script: String, in tab: Tab? = nil) async -> String {
            do {
                let value = try await (tab ?? self.tab).webView?.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
                return value.flatMap { $0 }.map { "\($0)" } ?? ""
            } catch {
                return "error: \(error.localizedDescription)"
            }
        }
        /// Kite's isolated world.
        func kite(_ script: String) async -> String {
            let value = try? await tab.webView?.kiteCallAsync(script, world: PageWorld(FeatureWorld.world))
            return value.map { "\($0)" } ?? ""
        }
        func open(_ url: String, in tab: Tab? = nil) async {
            let tab = tab ?? self.tab!
            PasswordUI.hideDropdown()
            let target = URL(string: url)!
            tab.load(target)
            _ = await poll(10) { tab.webView?.url == target && tab.webView?.isLoading == false }
        }
        /// A real (trusted) click in the page, through DevTools' input events.
        func click(_ x: Double, _ y: Double) async {
            guard let view else { return }
            for type in ["mousePressed", "mouseReleased"] {
                _ = try? await view.devTools("Input.dispatchMouseEvent", ["type": type, "x": x, "y": y, "button": "left", "clickCount": 1])
            }
        }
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

        func run() async {
            check(EngineMode.running == .chromium, "the run is on Chromium", "\(EngineMode.running)")
            guard ChromiumRuntime.shared.isStarted else { check(false, "the engine started"); return }
            let server: SelfTestHTTPServer
            do {
                server = try SelfTestHTTPServer(routeWithHeaders: { path, _ in
                    let page = path.split(separator: "?").first.map(String.init) ?? path
                    let body: String = switch page {
                    case "/login": "<form action='/done'><input name=u autocomplete=username style='position:absolute;left:20px;top:40px;width:200px;height:24px'><input name=p type=password style='position:absolute;left:20px;top:120px;width:200px;height:24px'><button style='position:absolute;left:20px;top:200px'>Sign in</button></form>"
                    case "/address": "<form action='/done'><input id=name name=name autocomplete=name style='position:absolute;left:20px;top:40px;width:200px;height:24px'><input id=street name=street autocomplete=street-address style='position:absolute;left:20px;top:100px;width:200px;height:24px'><input id=city name=city autocomplete=address-level2 style='position:absolute;left:20px;top:160px;width:200px;height:24px'><input id=zip name=zip autocomplete=postal-code style='position:absolute;left:20px;top:220px;width:200px;height:24px'><button>Send</button></form>"
                    case "/framed": "<iframe src='OTHER/card' style='position:absolute;left:100px;top:200px;width:400px;height:200px;border:0'></iframe>"
                    case "/card": "<input name=cc autocomplete=cc-number>"
                    case "/storage": "<script>localStorage.setItem('kite-test', 'stored')</script>"
                    default: "Welcome"
                    }
                    return .init(body: Data(("<!doctype html><meta charset=utf-8><title>t</title>" + body).utf8))
                })
            } catch { check(false, "server", "\(error)"); return }
            let port = await server.start()
            base = "http://127.0.0.1:\(port)"
            other = "http://localhost:\(port)"
            controller = app.windows.first { !$0.model.isPrivate } ?? app.openWindow(model: BrowserModel(isPrivate: false))
            tab = controller.model.newTab(url: URL(string: base + "/done"))
            controller.showSelectedTab()
            _ = await poll(10) { view?.isLoading == false && view?.url != nil }
            check(view != nil, "tabs are Chromium tabs", String(describing: tab.webView.map { type(of: $0) }))
            guard view != nil else { return }

            // `-KiteChromiumLoginSelfTestOnly passwords,passkeys,…`: some parts only.
            let only = Set((LaunchArguments.string("KiteChromiumLoginSelfTestOnly") ?? "").split(separator: ",").map(String.init))
            func wanted(_ part: String) -> Bool { only.isEmpty || only.contains(part) }
            if wanted("engine") { enginesOwnOff() }
            if wanted("passwords") { await passwords() }
            if wanted("autofill") { await autofill() }
            if wanted("frames") { await framedField() }
            if wanted("loginsync") { await loginSyncReports() }
            if wanted("passkeys") { await passkeys() }
            if wanted("cookies") { await migration() }
            if wanted("private") { await privateWindow() }
        }

        // MARK: The engine's own

        func enginesOwnOff() {
            let runtime = ChromiumRuntime.shared
            check(ChromiumLogins.enginesOwnAreOff(runtime.defaultProfile), "the engine's own password manager and autofill are off")
            check(ChromiumLogins.enginesOwnAreOff(runtime.profile(isPrivate: true)), "also in the off-the-record profile")
        }

        // MARK: Passwords

        func passwords() async {
            let store = PasswordStore.shared
            let origin = SiteOrigin(string: base)!
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                store.save([(Login(origin: origin, username: "alice"), "Seeded-1")]) { _ in done.resume() }
            }
            await open(base + "/login")
            let filled = await poll(6) { await js("return document.querySelector('[name=p]').value") == "Seeded-1" }
            let username = await js("return document.querySelector('[name=u]').value")
            check(filled, "a saved login is filled on load", username)
            check(PasswordManager.shared.document(of: tab.webView!)?.origin == origin, "the password manager knows the page's document")

            for login in store.logins { store.delete(login) }
            _ = await poll(2) { store.logins.isEmpty }
            await open(base + "/login")
            _ = await js("document.querySelector('[name=u]').value = 'carol'; document.querySelector('[name=p]').value = 'First-1'; document.querySelector('button').click(); return 1")
            let asked = await poll(6) { PasswordUI.prompt != nil }
            check(asked && PasswordManager.shared.offer(for: tab)?.mode == .save, "signing in offers to save the login (Kite's bubble)")
            check(PasswordManager.shared.offer(for: tab)?.username == "carol", "with the username typed")
            PasswordUI.prompt?.perform(NSSelectorFromString("save"))
            let kept = await poll(3) { store.logins.contains { $0.origin == origin && $0.username == "carol" } }
            check(kept, "Save keeps it")
            PasswordUI.prompt?.close()

            // The list of saved logins under the field, from a real click, and a pick fills.
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                store.save([(Login(origin: origin, username: "bob"), "Seeded-2")]) { _ in done.resume() }
            }
            await open(base + "/login")
            await sleep(0.6)
            await click(60, 130)
            let shown = await poll(3) { PasswordUI.isDropdownShown }
            check(shown, "a click on the password field shows the saved logins")
            if shown {
                await sleep(PasswordUI.earlyInput + 0.1)
                clickFirstRow()
                let picked = await poll(3) {
                    let value = await js("return document.querySelector('[name=p]').value")
                    return value.hasPrefix("First") || value.hasPrefix("Seeded")
                }
                check(picked, "picking one fills it")
            }
            PasswordUI.hideDropdown()
            for login in store.logins { store.delete(login) }
        }

        // MARK: Autofill

        func autofill() async {
            let address = SavedAddress(fields: ["given": "Ada", "family": "Lovelace", "street": "1 Test Street", "city": "Budapest",
                                                "postal": "1011", "country": "HU"])
            _ = AutofillStore.shared.save(address)
            await open(base + "/address")
            await sleep(0.5)
            await click(60, 50)
            let loaded = await poll(4) { await kite("return typeof window.__kiteAf") == "object" }
            check(loaded, "the autofill script loads in Kite's isolated world on the first focus")
            if !PasswordUI.isDropdownShown {
                _ = await js("document.activeElement && document.activeElement.blur(); return 1")
                await sleep(0.3)
                await click(60, 50)
            }
            let shown = await poll(3) { PasswordUI.isDropdownShown }
            check(shown, "a click on an address field shows the saved address")
            if shown {
                await sleep(PasswordUI.earlyInput + 0.1)
                clickFirstRow()
                let filled = await poll(3) { await js("return document.querySelector('#city').value") == "Budapest" }
                let values = await js("return [...document.querySelectorAll('input')].map(e => e.value).join('|')")
                check(filled, "picking it fills the form", values)
            }
            PasswordUI.hideDropdown()
            for saved in AutofillStore.shared.addresses { AutofillStore.shared.deleteAddress(saved.id) }
        }

        func framedField() async {
            // The page names its frame's origin: another site (localhost vs 127.0.0.1), so its own renderer.
            let page = base + "/framed"
            await open(page)
            _ = await js("document.querySelector('iframe').src = '\(other)/card'; return 1")
            await sleep(1.5)
            let corner = await view?.frameOriginInPage(documentURL: URL(string: other + "/card"))
            check(corner.map { abs($0.x - 100) < 1 && abs($0.y - 200) < 1 } ?? false, "a field in another site's frame is placed in the page", String(describing: corner))
        }

        // MARK: LoginSync

        func loginSyncReports() async {
            // LoginSync's page script and handler are only in tabs where it syncs (never in test runs): this run gives
            // the tab the handler and runs the script in the page's Kite isolated world, as the bridge extension would.
            await open(base + "/storage")
            if let controller = tab.webView?.configuration.userContentController as? KiteUserContentController,
               controller.handlers[LoginSync.handlerName] == nil {
                controller.add(LoginSync.shared, contentWorld: FeatureWorld.world, name: LoginSync.handlerName)
            }
            let before = LoginSync.reportsForTesting
            _ = await kite(PageStorageReport.source(handlerName: LoginSync.handlerName) + "; return 1")
            let reported = await poll(6) { LoginSync.reportsForTesting > before }
            check(reported, "a Chromium page's localStorage report reaches LoginSync")

            // LoginSync's store while Chromium runs: another device's site storage goes to the Chromium profile.
            let store = EngineAwareLocalStore(webKit: WebKitLocalStore(dataStore: Profiles.dataStore))
            let read = await store.readStorage(origin: base)
            check(read?["kite-test"] == "stored", "LoginSync reads a Chromium site's storage from the engine", String(describing: read))
            let wrote = await store.writeStorage(origin: base, set: ["synced": "yes"], remove: ["kite-test"])
            await open(base + "/done?storage")
            let seen = await js("return [localStorage.getItem('synced'), localStorage.getItem('kite-test')].join(',')")
            check(wrote && seen == "yes,", "and writes it there (the page sees it)", "\(wrote) \(seen)")
            let webKitSide = await WebKitLocalStore(dataStore: Profiles.dataStore).readStorage(origin: base)
            check(webKitSide?["synced"] == "yes", "and in WebKit too, for when the site opens there", String(describing: webKitSide))
            await open(other + "/done?away")
            let noTab = await store.readStorage(origin: base)
            check(noTab?["synced"] == "yes", "also with no tab of the site open (Kite's hidden tab)", String(describing: noTab))
        }

        // MARK: Passkeys

        let getPasskey = "return await navigator.credentials.get({ publicKey: { challenge: new Uint8Array(16) } }).then(() => 'ok', (e) => e.name)"

        func passkeys() async {
            Preferences.shared.passkeyRelay = false
            ChromiumBridge.shared.refresh()
            await open(base + "/done?off")
            check(await js("return String(CredentialsContainer.prototype.get).includes('[native code]')") == "0",
                  "relay off: Kite's passkey script is in the page (Chromium adds the API after document start)")
            let started = Date()
            let refused = await js(getPasskey)
            check(refused == "NotAllowedError" && Date().timeIntervalSince(started) < 3,
                  "relay off: a passkey request is refused at once (no hidden Chromium dialog)", "\(refused) after \(Date().timeIntervalSince(started))s")
            check(await js("return await PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable()") == "0",
                  "and no platform authenticator is offered")
            check(await js("return await navigator.credentials.get({ password: true }).then((c) => String(c), (e) => e.name)") == "null",
                  "a password credential request still goes to the engine (nothing: its password manager is off)")

            Preferences.shared.passkeyRelay = true
            ChromiumBridge.shared.refresh()
            await sleep(0.5)
            let relayTab = controller.model.newTab(url: URL(string: base + "/done?on"))
            controller.showSelectedTab()
            _ = await poll(10) { relayTab.webView?.isLoading == false && relayTab.webView?.url != nil }
            await sleep(0.3)
            check(await js("return await PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable()", in: relayTab) == "1",
                  "relay on: the passkey script answers in the page")
            PasskeyLog.flush()
            let before = (try? String(contentsOf: PasskeyLog.file, encoding: .utf8)) ?? ""
            let answer = await js(getPasskey, in: relayTab)
            PasskeyLog.flush()
            let log = ((try? String(contentsOf: PasskeyLog.file, encoding: .utf8)) ?? "").dropFirst(before.count)
            check(answer == "NotAllowedError" && log.contains("get 127.0.0.1: refused"),
                  "a request reaches the relay, which checks it (plain http: refused)", "\(answer) / \(log.suffix(200))")
            controller.model.close(relayTab)
            Preferences.shared.passkeyRelay = false
            ChromiumBridge.shared.refresh()
        }

        // MARK: Cookies

        func webKitCookies() async -> [HTTPCookie] {
            await withCheckedContinuation { continuation in Profiles.dataStore.httpCookieStore.getAllCookies { continuation.resume(returning: $0) } }
        }
        func setWebKit(_ properties: [HTTPCookiePropertyKey: Any]) async {
            guard let cookie = HTTPCookie(properties: properties) else { check(false, "a test cookie"); return }
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in Profiles.dataStore.httpCookieStore.setCookie(cookie) { done.resume() } }
        }

        func migration() async {
            let migration = EngineLoginMigration.shared
            _ = await poll(15) { migration.movedOver }
            check(migration.movedOver, "the first run moved WebKit's cookies over")
            check(FileManager.default.fileExists(atPath: migration.stateFile.path), "and keeps what both jars agreed on")
            let state = (try? String(contentsOf: migration.stateFile, encoding: .utf8)) ?? ""

            // WebKit → Chromium: host-only, a domain cookie, a secure one.
            let year = Date().addingTimeInterval(365 * 86400)
            await setWebKit([.name: "wk1", .value: "v1", .domain: "127.0.0.1", .path: "/", .expires: year])
            await setWebKit([.name: "wkdomain", .value: "d1", .domain: ".example.test", .path: "/", .expires: year])
            await setWebKit([.name: "wksecure", .value: "s1", .domain: "secure.example.test", .path: "/", .secure: "TRUE",
                             HTTPCookiePropertyKey("HttpOnly"): "TRUE", .sameSitePolicy: HTTPCookieStringPolicy.sameSiteLax.rawValue, .expires: year])
            await migration.pushToEngine()
            let local = await migration.engineCookiesForTesting(host: "127.0.0.1")
            check(local["wk1"] == "v1", "a WebKit cookie reaches Chromium", "\(local.keys.sorted())")
            check(await migration.engineCookiesForTesting(host: "example.test")["wkdomain"] == "d1", "a domain cookie too")
            check(await migration.engineCookiesForTesting(host: "secure.example.test")["wksecure"] == "s1", "a secure, HttpOnly, SameSite=Lax one too")
            await open(base + "/done?cookies")
            let pageCookies = await js("return document.cookie")
            check(pageCookies.contains("wk1=v1"), "and the Chromium page has it", pageCookies)
            check(!state.contains("v1") && !((try? String(contentsOf: migration.stateFile, encoding: .utf8)) ?? "").contains("wk1"),
                  "the state file holds no cookie names or values")

            // Chromium → WebKit.
            _ = await js("document.cookie = 'cr1=v2; path=/; max-age=3600'; return 1")
            await migration.pushToEngine()
            check(await webKitCookies().contains { $0.name == "cr1" && $0.value == "v2" && $0.domain == "127.0.0.1" }, "a Chromium cookie reaches WebKit")

            // Changes and deletions, each way.
            await setWebKit([.name: "wk1", .value: "v1b", .domain: "127.0.0.1", .path: "/", .expires: year])
            await migration.pushToEngine()
            check(await migration.engineCookiesForTesting(host: "127.0.0.1")["wk1"] == "v1b", "a changed WebKit cookie changes in Chromium")
            _ = await js("document.cookie = 'cr1=v3; path=/; max-age=3600'; return 1")
            await migration.pushToEngine()
            check(await webKitCookies().contains { $0.name == "cr1" && $0.value == "v3" }, "a changed Chromium cookie changes in WebKit")
            _ = await js("document.cookie = 'cr1=; path=/; max-age=0'; return 1")
            await migration.pushToEngine()
            check(await !webKitCookies().contains { $0.name == "cr1" }, "a cookie deleted in Chromium goes from WebKit")
            if let cookie = await webKitCookies().first(where: { $0.name == "wkdomain" }) {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in Profiles.dataStore.httpCookieStore.delete(cookie) { done.resume() } }
            }
            await migration.pushToEngine()
            check(await migration.engineCookiesForTesting(host: "example.test")["wkdomain"] == "d1" && migration.lastCounts.toWebKit == 1,
                  "a cookie WebKit lost by itself (nobody was on the site there) comes back", "\(migration.lastCounts)")
            if let cookie = await webKitCookies().first(where: { $0.name == "wkdomain" }) {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in Profiles.dataStore.httpCookieStore.delete(cookie) { done.resume() } }
            }
            migration.visited(URL(string: "https://www.example.test/"), in: .webkit)
            await migration.pushToEngine()
            check(await migration.engineCookiesForTesting(host: "example.test")["wkdomain"] == nil, "one deleted while the user was on it in WebKit goes from Chromium")
            await signInsKept(migration, year)

            await migration.pushToEngine()
            check(migration.lastCounts == .init(), "another run changes nothing", "\(migration.lastCounts)")

            // Only when engines switch: a WebKit change alone starts no run.
            let runsBefore = migration.runs
            await setWebKit([.name: "idle", .value: "i1", .domain: "idle.example.test", .path: "/", .expires: year])
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            check(migration.runs == runsBefore, "a cookie change alone starts no sync", "\(migration.runs - runsBefore) runs")
            // A tab moving a site to the other engine syncs only that site.
            await setWebKit([.name: "siteA", .value: "a1", .domain: "a.example.test", .path: "/", .expires: year])
            await setWebKit([.name: "siteB", .value: "b1", .domain: "b.example.test", .path: "/", .expires: year])
            await migration.syncSite(URL(string: "https://a.example.test/page")!)
            check(await migration.engineCookiesForTesting(host: "a.example.test")["siteA"] == "a1", "switching a site's engine brings its cookies")
            check(await migration.engineCookiesForTesting(host: "b.example.test")["siteB"] == nil
                  && migration.lastCounts.toEngine == 1, "and only that site's", "\(migration.lastCounts)")
            await migration.pushToEngine()
            check(await migration.engineCookiesForTesting(host: "b.example.test")["siteB"] == "b1"
                  && migration.lastCounts.toEngine == 2, "a full sync then copies only what is left (the difference)", "\(migration.lastCounts)")
        }

        /// What used to sign people out.
        func signInsKept(_ migration: EngineLoginMigration, _ year: Date) async {
            // Chromium refuses it (a __Host- cookie needs `secure`): it must not pass for one deleted there later.
            await setWebKit([.name: "__Host-odd", .value: "h1", .domain: "127.0.0.1", .path: "/", .expires: year])
            await migration.pushToEngine()
            await migration.pushToEngine()
            check(await webKitCookies().contains { $0.name == "__Host-odd" }, "a cookie Chromium refuses stays in WebKit")
            if let odd = await webKitCookies().first(where: { $0.name == "__Host-odd" }) {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in Profiles.dataStore.httpCookieStore.delete(odd) { done.resume() } }
            }
            // Signed in on Chromium while WebKit has a visitor's cookie of the same name.
            await setWebKit([.name: "SID", .value: "visitor", .domain: "127.0.0.1", .path: "/", .expires: year])
            _ = await js("document.cookie = 'SID=signed-in; path=/; max-age=86400'; return 1")
            migration.visited(URL(string: base), in: .chromium)
            await migration.pushToEngine()
            let chromium = await migration.engineCookiesForTesting(host: "127.0.0.1")["SID"]
            let webKitSID = await webKitCookies().first { $0.name == "SID" }?.value
            check(chromium == "signed-in" && webKitSID == "signed-in",
                  "the sign-in just made in Chromium wins over WebKit's visitor cookie", String(describing: chromium))
            // Both changed, the tab leaves WebKit.
            await setWebKit([.name: "SID", .value: "from-webkit", .domain: "127.0.0.1", .path: "/", .expires: year])
            _ = await js("document.cookie = 'SID=old; path=/; max-age=86400'; return 1")
            await migration.syncSite(URL(string: base)!, leaving: .webkit)
            check(await migration.engineCookiesForTesting(host: "127.0.0.1")["SID"] == "from-webkit", "switching engines, the one left wins")
            // WebKit cuts a script's cookie to 7 days.
            await setWebKit([.name: "SID", .value: "from-webkit", .domain: "127.0.0.1", .path: "/", .expires: Date().addingTimeInterval(7 * 86400)])
            await migration.pushToEngine()
            check((await webKitCookies()).first { $0.name == "SID" }?.expiresDate.map { $0 > Date().addingTimeInterval(300 * 86400) } == true,
                  "a copy that only ends sooner doesn't shorten the sign-in")
            // localStorage goes along, both ways, and so does a sign-out.
            _ = await js("localStorage.setItem('token', 't1'); return 1")
            if let view, let storage = await EngineLoginMigration.storage(of: view, for: URL(string: base + "/any")!) {
                await migration.syncSite(URL(string: base)!, leaving: .chromium, storage: storage, timeout: 10)
                let webKit = WebKitLocalStore(dataStore: Profiles.dataStore)
                check(await webKit.readStorage(origin: base)?["token"] == "t1", "a switching page's localStorage goes to WebKit")
                _ = await webKit.writeStorage(origin: base, set: ["token": "t2"], remove: [])
                await migration.syncSite(URL(string: base)!, leaving: .webkit, storage: .init(origin: base, items: ["token": "t2"]), timeout: 10)
                check(await js("return localStorage.getItem('token')") == "t2", "and back to Chromium")
                await migration.syncSite(URL(string: base)!, leaving: .webkit, storage: .init(origin: base, items: ["theme": "x"]), timeout: 10)
                check(await js("return String(localStorage.getItem('token')) + localStorage.getItem('theme')") == "nullx", "a sign-out there goes along too")
            } else { check(false, "the page's localStorage is read") }
            check(await EngineLoginMigration.storage(of: tab.webView!, for: URL(string: "https://other.example/")!) == nil, "never another site's")
            // It returns in time even when the work takes longer.
            let start = Date()
            await setWebKit([.name: "late", .value: "1", .domain: "127.0.0.1", .path: "/", .expires: year])
            let late = await migration.syncSite(URL(string: base)!, leaving: .webkit, timeout: 0.0)
            check(Date().timeIntervalSince(start) < 1 && late != nil, "a slow sync doesn't hold the page up", "\(Date().timeIntervalSince(start))")
            check(await late?.value == true, "and says when something still arrived")
            await migration.pushToEngine()
        }

        // MARK: Private windows

        func privateWindow() async {
            let normal = (controller!, tab!)
            controller = app.openWindow(model: BrowserModel(isPrivate: true))
            tab = controller.model.newTab(url: URL(string: base + "/done?private"))
            controller.showSelectedTab()
            _ = await poll(10) { view?.isLoading == false && view?.url != nil }
            check(view?.isPrivatePage == true, "a private window's tab is in the off-the-record profile")
            check(await js("return document.cookie").contains("wk1") == false, "it doesn't get the normal profile's cookies")
            _ = await js("document.cookie = 'private1=p; path=/; max-age=3600'; return 1")
            await EngineLoginMigration.shared.pushToEngine()
            check(await !webKitCookies().contains { $0.name == "private1" }, "its cookies never reach the WebKit jar")
            check(await EngineLoginMigration.shared.engineCookiesForTesting(host: "127.0.0.1")["private1"] == nil,
                  "nor the normal Chromium profile")
            // Its logins aren't offered for saving.
            await open(base + "/login")
            _ = await js("document.querySelector('[name=u]').value = 'eve'; document.querySelector('[name=p]').value = 'Secret-9'; document.querySelector('button').click(); return 1")
            check(await !poll(1.5) { PasswordUI.prompt != nil } && PasswordStore.shared.logins.isEmpty, "a private window never offers to save a login")
            controller.close()
            (controller, tab) = normal
        }
    }
}
#endif
