#if DEBUG
import AppKit
import WebKit

/// The passkey relay without Chrome (docs/passkey-relay.md): the setting is off by default, what Kite refuses before
/// it would start the helper, which pages get their site's document prepared ahead (a dry run in background runs:
/// decided and logged, no Chrome starts), the full screen cover's own Space, Chrome's signature check and the log.
/// Pages are https documents loaded from strings (`loadHTMLString` with an https base address), so nothing goes to
/// the network. The real-Chrome path (sheet over Kite, windowed and in full screen) needs a desktop session and is
/// checked by hand (the doc's "Testing" section).
/// Run invisibly (debug app bundle, own data dir):
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO -KitePasskeySelfTest YES
/// Prints "PASSKEY SELFTEST: n passed, m failed" and quits.
@MainActor
enum PasskeySelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KitePasskeySelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        let runner = Runner(app)
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { MainActor.assumeIsolated { runner.check(false, "timed out"); runner.finish() } }
        Task { @MainActor in await runner.run(); runner.finish() }
    }

    @MainActor final class Runner {
        let app: AppDelegate
        var passed = 0, failed = 0
        /// A normal tab that had the script while the setting was on.
        var media: Tab?
        init(_ app: AppDelegate) { self.app = app }

        func check(_ ok: Bool, _ name: String) { if ok { passed += 1 } else { failed += 1 }; print("  \(ok ? "ok  " : "FAIL") \(name)"); fflush(stdout) }
        func finish() { print("PASSKEY SELFTEST: \(passed) passed, \(failed) failed"); fflush(stdout); exit(failed == 0 ? 0 : 1) }
        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        func poll(_ timeout: Double = 4, _ condition: () async -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if await condition() { return true }; await sleep(0.05) }
            return await condition()
        }

        // MARK: Pages

        /// A tab of a (normal or private) window showing `html` as the document of `address` (https).
        func page(_ address: String, _ html: String, privateWindow: Bool = false, in existing: Tab? = nil) async -> Tab? {
            let tab: Tab
            if let existing {
                tab = existing
            } else {
                let controller = app.windows.first { $0.model.isPrivate == privateWindow }
                    ?? app.openWindow(model: BrowserModel(isPrivate: privateWindow))
                tab = controller.model.newTab(url: nil)
                tab.makeWebView()   // a tab without an address shows the new tab page and has none yet
                controller.showSelectedTab()
            }
            guard await poll(4, { tab.webView != nil }), let view = tab.webView, let url = URL(string: address) else {
                print("  page \(address): no web view"); return nil
            }
            view.loadHTMLString("<!doctype html><meta charset=utf-8>" + html, baseURL: url)
            guard await poll(6, { view.url == url && !view.isLoading }) else {
                print("  page \(address): not loaded (\(view.url?.absoluteString ?? "no address"), loading \(view.isLoading), window \(view.window != nil))")
                return nil
            }
            await sleep(0.2)
            return tab
        }

        func js(_ tab: Tab?, _ script: String) async -> String {
            guard let view = tab?.webView else { return "no page" }
            do {
                let value = try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
                return value.map { "\($0)" } ?? "undefined"
            } catch { return "error \(error.localizedDescription)" }
        }

        /// Focus in a field: off-screen windows send no focus events of their own (AutofillSelfTest).
        func focus(_ tab: Tab?, _ selector: String) async {
            _ = await js(tab, "const e = document.querySelector('\(selector)'); e.focus(); e.dispatchEvent(new FocusEvent('focusin', { bubbles: true, composed: true })); return 1")
            await sleep(0.3)
        }

        func log() -> String { PasskeyLog.flush(); return (try? String(contentsOf: PasskeyLog.file, encoding: .utf8)) ?? "" }
        func count(_ needle: String) -> Int { log().components(separatedBy: needle).count - 1 }

        static func create(rp: String = "", user: String = "selftest-user-ada") -> String {
            """
            try {
              await navigator.credentials.create({ publicKey: { rp: { name: 'x'\(rp) }, user: { id: new Uint8Array([1, 2, 3]),
                name: '\(user)', displayName: 'Ada' }, challenge: new Uint8Array(32).fill(7),
                pubKeyCredParams: [{ type: 'public-key', alg: -7 }] } });
              return 'credential';
            } catch (e) { return e.name; }
            """
        }

        static let passkeyPage = """
            <input id=plain name=q><input id=user name=user autocomplete="username webauthn"><button>Sign in</button>
            <script>if (location.search.includes('auto')) PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable();</script>
            """

        // MARK: Run

        func run() async {
            try? FileManager.default.removeItem(at: PasskeyLog.file)
            check(AppPaths.isOverridden && PasskeyLog.file.path.hasPrefix(AppPaths.overrideFolder?.path ?? "/nowhere"),
                  "the log goes into the test's data folder (\(PasskeyLog.folder.path))")
            check(PasskeyHelper.profileFolder.path.hasPrefix(AppPaths.support.path), "the helper profile belongs to the Kite profile's folder")

            // Off by default: no script, no handler, WebKit's own navigator.credentials.
            check(!Preferences.shared.passkeyRelay, "passkeys through Chrome are off by default")
            check(!AgentTools.agentMayChange("passkeyRelay"), "AI agents can't turn it on")
            let off = await page("https://login.test/off", "<p>off</p>")
            check(await js(off, "return typeof (window.webkit && window.webkit.messageHandlers.kitePasskey)") == "undefined",
                  "while off, pages have no passkey handler")
            check(await js(off, "return String(String(navigator.credentials.create).includes('[native code]'))") == "true",
                  "while off, navigator.credentials is WebKit's own")

            // On, through the setting (the same path as the settings page).
            check(SettingsStore.entries.first { $0.key == "passkeyRelay" }?.set(true) == true && Preferences.shared.passkeyRelay,
                  "the setting turns it on")
            let reopened = await page("https://login.test/on", "<p>again</p>", in: off)
            let handler = await js(reopened, "return typeof window.webkit.messageHandlers.kitePasskey")
            let native = await js(reopened, "return String(String(navigator.credentials.create).includes('[native code]'))")
            check(handler == "object" && native == "false", "a tab open before it was turned on gets it at its next page (\(handler), native \(native))")

            await guards()
            pureChecks()
            await preparations()
            await turnedOff()
            signature()
            await coverSpace()
            check(!PasskeyRelay.shared.helperRunning, "no helper Chrome was started during the whole run")
            logRotates()
        }

        /// Refusals before Chrome would start.
        func guards() async {
            let signin = await page("https://login.test/signin", "<button>Register</button>")
            let started = Date()
            let plain = await js(signin, Self.create())
            check(plain == "NotAllowedError", "a request without the user's own click is refused (\(plain))")
            check(Date().timeIntervalSince(started) < 2, "at once, without starting Chrome")
            let foreign = await js(signin, Self.create(rp: ", id: 'example.com'"))
            check(foreign == "SecurityError", "a relying party ID of another site is refused (\(foreign))")
            let suffix = await js(signin, Self.create(rp: ", id: 'test'"))
            check(suffix == "SecurityError", "a relying party ID without a dot is refused (\(suffix))")
            let getForeign = await js(signin, """
                try { await navigator.credentials.get({ publicKey: { challenge: new Uint8Array(32), rpId: 'example.com' } }); return 'credential'; }
                catch (e) { return e.name; }
                """)
            check(getForeign == "SecurityError", "a sign-in for another site is refused (\(getForeign))")
            let sub = await page("https://auth.login.test/x", "<p>sub</p>")
            let parent = await js(sub, Self.create(rp: ", id: 'login.test'"))
            check(parent == "NotAllowedError" && log().contains("create auth.login.test: refused, no click"),
                  "a parent domain as relying party passes the origin check and stops at the missing click (\(parent))")
            let platform = await js(signin, "return String(await PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable())")
            check(platform == "true", "pages are told a platform authenticator is there")
            let conditional = await js(signin, "return String(await PublicKeyCredential.isConditionalMediationAvailable())")
            check(conditional == "false", "passkey autofill is not offered")
            let text = log()
            check(text.contains("create login.test: refused, no click"), "the refusal is in passkey.log with the host")
            check(text.contains("create login.test: refused, SecurityError"), "the relying party refusal is logged")
            check(!text.contains("selftest-user-ada") && !text.contains("signin") && !text.contains("BwcH"),
                  "the log holds no user name, path or challenge")
        }

        /// The origin rules, case by case.
        func pureChecks() {
            let page = URL(string: "https://login.test/a?b=c")
            let ok = { (r: Result<String, PasskeyRelay.Refusal>) -> String in
                switch r { case .success(let o): return o; case .failure(let f): return f.name }
            }
            func create(_ id: Any?, host: String = "login.test", scheme: String = "https", port: Int = 0, url: URL? = page) -> String {
                var rp: [String: Any] = ["name": "x"]
                if let id { rp["id"] = id }
                return ok(PasskeyRelay.check("create", options: ["rp": rp], scheme: scheme, host: host, port: port, pageURL: url))
            }
            check(create(nil) == "https://login.test", "same origin, no relying party ID: the host")
            check(create("LOGIN.test", host: "Login.Test") == "https://login.test", "letter case does not matter")
            check(create(nil, scheme: "http", url: URL(string: "http://login.test/")) == "NotAllowedError", "plain http is refused")
            check(create(nil, host: "pay.test") == "NotAllowedError", "a frame of another origin than the page is refused")
            check(create(nil, port: 8443) == "NotAllowedError", "another port is another origin")
            check(create(nil, port: 8443, url: URL(string: "https://login.test:8443/")) == "https://login.test:8443", "a page on its own port keeps it")
            check(create("evil-login.test") == "SecurityError", "a look-alike suffix is no parent domain")
            check(create(".login.test") == "SecurityError", "a leading dot is refused")
            check(create("sub.login.test") == "SecurityError", "a child domain is refused")
            check(create(7) == "TypeError", "a relying party ID that is not text is a TypeError")
            let get = ok(PasskeyRelay.check("get", options: ["rpId": "login.test"], scheme: "https", host: "a.login.test", port: 0,
                                            pageURL: URL(string: "https://a.login.test/")))
            check(get == "https://a.login.test", "a sign-in may name the parent domain")
            check(PasskeyRelay.explain("NotAllowedError", "WebAuthn is not supported on sites with TLS certificate errors", shown: false)?.contains("certificate") == true,
                  "Chrome's certificate refusal is explained")
            check(PasskeyRelay.explain("NotAllowedError", "", shown: true) == nil, "a sheet the user closed needs no message")
            // The helper tab's requests: only its own document loads, once; a refresh or redirect elsewhere is aborted
            // (Chrome then keeps the document), everything else blocked.
            let site = "https://idmsa.apple.com"
            check(PasskeyHelper.decide(url: site + "/robots.txt", isDocument: true, origin: site, settled: false) == nil,
                  "the site's document loads")
            check(PasskeyHelper.decide(url: "https://www.apple.com/filenotfound", isDocument: true, origin: site, settled: false) == "Aborted",
                  "a refresh or redirect to another site is aborted, not blocked")
            check(PasskeyHelper.decide(url: site + "/", isDocument: true, origin: site, settled: true) == "Aborted",
                  "once the document is loaded, not even the same site replaces it")
            check(PasskeyHelper.decide(url: site + "/app.js", isDocument: false, origin: site, settled: false) == "BlockedByClient",
                  "everything but the document is blocked")
            check(PasskeyHelper.decide(url: site + "/", isDocument: true, origin: nil, settled: false) == "Aborted",
                  "a tab without a site loads nothing")
            check(PasskeyHelper.idleLimit <= 60, "speculative helper Chrome closes promptly when unused (\(Int(PasskeyHelper.idleLimit))s)")
            if let window = app.windows.first?.browserWindow, let screen = window.screen ?? NSScreen.main {
                let savedFrame = window.frame, savedStyle = window.styleMask, savedBehavior = window.collectionBehavior
                let edge = EdgeFullScreen(window)
                window.edgeFullScreen = edge
                edge.cover(NSRect(origin: savedFrame.origin, size: screen.frame.size))
                check(PasskeyRelay.isFullScreen(window, screen: screen), "passkey relay treats edge-to-edge full screen as full screen")
                edge.finish()
                window.setFrame(savedFrame, display: false)
                window.styleMask = savedStyle
                window.collectionBehavior = savedBehavior
            }
        }

        /// Which pages get their site's document prepared ahead (dry run: logged, no Chrome).
        func preparations() async {
            try? FileManager.default.removeItem(at: PasskeyLog.file)
            check(PasskeyRelay.dryRun, "preparations are a dry run in background test runs")
            UserDefaults.standard.set(["https://media.test"], forKey: PasskeyRelay.rememberedKey)
            let auth = await page("https://auth.test/passkey", Self.passkeyPage)
            await focus(auth, "#plain")
            check(count("prepare auth.test") == 0, "a plain field prepares nothing")
            await focus(auth, "#user")
            check(await poll(2) { self.count("prepare auth.test (autofill field), dry run") == 1 }, "focus in a webauthn field prepares")
            _ = await js(auth, "return await PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable()")
            await sleep(0.3)
            check(count("prepare auth.test") == 1, "once per document")
            _ = await page("https://auth.test/passkey?auto=1", Self.passkeyPage, in: auth)
            await focus(auth, "#user")
            check(count("prepare auth.test") == 1, "a site is prepared at most once in 30 s")
            let news = await page("https://news.test/passkey?auto=1", Self.passkeyPage)
            check(await poll(2) { self.count("prepare news.test (platform check) skipped: only a passkey field or a site used before starts Chrome") == 1 },
                  "a bare platform check starts no helper")
            await focus(news, "#user")
            check(await poll(2) { self.count("prepare news.test (autofill field), dry run") == 1 }, "a passkey field after the check still prepares")
            media = await page("https://media.test/passkey", Self.passkeyPage)
            check(await poll(2) { self.count("prepare media.test (used before), dry run") == 1 }, "a site used before is prepared on visit")
            let shop = await page("https://shop.test/passkey", Self.passkeyPage, privateWindow: true)
            check(shop?.webView.map(PasskeyRelay.isPrivate) == true, "the tab is private")
            check(auth?.webView.map(PasskeyRelay.isPrivate) == false, "a normal tab is not (its store is ephemeral in test runs too)")
            await focus(shop, "#user")
            _ = await js(shop, "return await PublicKeyCredential.isConditionalMediationAvailable()")
            await sleep(0.5)
            check(!log().contains("shop.test"), "a private tab prepares nothing")
            _ = await js(shop, Self.create())
            check(!log().contains("shop.test"), "a private request never logs its host")
            check(!log().contains("/passkey") && !log().contains("auto=1"), "the log holds hosts, no paths or queries")
            app.clearHistory(nil)
            check(PasskeyRelay.remembered().isEmpty, "Clear History forgets the sites where passkeys were used")
        }

        /// Turned off again: pages that still have the script are refused, nothing is prepared.
        func turnedOff() async {
            _ = SettingsStore.entries.first { $0.key == "passkeyRelay" }?.set(false)
            check(!Preferences.shared.passkeyRelay, "the setting turns it off")
            let still = await page("https://login.test/late", Self.passkeyPage, in: media)
            let answer = await js(still, Self.create())
            check(answer == "NotAllowedError" && log().contains("create login.test: refused, the setting is off"),
                  "a page that still has the script is refused (\(answer))")
            await focus(still, "#user")
            check(!log().contains("prepare login.test"), "and nothing is prepared")
        }

        /// The relay drives only a Chrome signed by Google.
        func signature() {
            check(!PasskeyHelper.isSignedByGoogle("/bin/ls"), "a program not signed by Google is refused")
            let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: PasskeyHelper.chromeID).flatMap { Bundle(url: $0)?.executablePath }
            if let chrome {
                check(PasskeyHelper.isSignedByGoogle(chrome), "the installed Google Chrome passes the signature check")
            } else {
                print("  skip no Google Chrome on this Mac: the signature check of a real Chrome was not run")
            }
        }

        /// The full screen cover's own Space (PasskeyCover): the window server must list the window in it. On
        /// macOS 27 the Space calls' return values are undefined, so the window server's own answer is checked,
        /// with a small window far off screen.
        func coverSpace() async {
            let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 40, height: 40), styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            let made = OverlaySpace.make(holding: window)
            check(made.space != nil, "the SkyLight Space calls are there and create a Space (\(made.why ?? "ok"))")
            if let space = made.space {
                let started = Date()
                let holds = await space.holds(within: 0.5)
                check(holds, "the window server lists the window in its own Space (\(String(format: "%.3f", Date().timeIntervalSince(started))) s)")
                space.end()
            }
        }

        func logRotates() {
            try? FileManager.default.removeItem(at: PasskeyLog.file)
            try? FileManager.default.removeItem(at: PasskeyLog.older)
            let line = String(repeating: "x", count: 1000)
            for _ in 0..<260 { PasskeyLog.add(line) }
            PasskeyLog.flush()
            let size = { (url: URL) in (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0 }
            check(FileManager.default.fileExists(atPath: PasskeyLog.older.path), "past 200 KB the log moves to passkey.1.log")
            check(size(PasskeyLog.file) < PasskeyLog.limit + 10 * 1024 && size(PasskeyLog.file) > 0, "the current log stays under the cap")
            PasskeyRelay.forgetSites()
            PasskeyLog.flush()
            check([PasskeyLog.file, PasskeyLog.older].allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "clearing history clears both passkey logs")
        }
    }
}

#endif
