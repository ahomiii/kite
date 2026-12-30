#if DEBUG
import AppKit
import WebKit

/// Address and card autofill on real pages from a loopback server (docs/autofill.md).
/// Run invisibly (debug app bundle, own data dir):
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -KitePasswordTest YES -KitePasswordStore memory -KiteAutofillSelfTest YES
/// `-KiteAutofillShots <folder>` also saves pictures of the bubbles and the dropdown.
/// Prints "AUTOFILL SELFTEST: n passed, m failed" and quits.
@MainActor
enum AutofillSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteAutofillSelfTest") else { return }
        guard PasswordStore.shared.isMemory else { print("AUTOFILL SELFTEST: needs -KitePasswordStore memory"); exit(2) }
        SessionStore.shared.windowsProvider = nil
        let runner = Runner(app)
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { MainActor.assumeIsolated { runner.check(false, "timed out"); runner.finish() } }
        Task { @MainActor in await runner.run(); runner.finish() }
    }

    nonisolated private static let pages: [String: String] = [
        "/checkout": """
            <form action="/thanks"><input name="q1" autocomplete="shipping name"><input autocomplete="shipping street-address" name="q2">
            <input autocomplete="shipping postal-code" name="q3"><input autocomplete="shipping address-level2" name="q4">
            <select autocomplete="shipping country" name="q5"><option value="">-<option value="DE">Germany<option value="HU">Hungary</select>
            <input autocomplete="shipping email" name="q6" value="typed@example.com">
            <input autocomplete="shipping tel" name="trap1" style="opacity:0"><input autocomplete="shipping organization" name="trap2" style="position:absolute;left:-5000px">
            <div style="opacity:0"><input autocomplete="shipping family-name" name="trap3"></div>
            <input autocomplete="billing name" name="b1"><input autocomplete="billing street-address" name="b2"><input autocomplete="billing postal-code" name="b3">
            <input autocomplete="cc-name" name="c1"><input autocomplete="cc-number" name="c2"><input autocomplete="cc-exp" name="c3" placeholder="MM / YY"><input autocomplete="cc-csc" name="c4">
            <button>Pay</button></form>
            """,
        "/hu": """
            <form action="/thanks"><label>Vezetéknév <input name="a1"></label><label>Keresztnév <input name="a2"></label><label>Irányítószám <input name="a3"></label>
            <label>Város <input name="a4"></label><label>Utca, házszám <input name="a5"></label><label>Telefonszám <input name="a6"></label>
            <label>Kártyaszám <input name="k1"></label><label>Lejárat (HH/ÉÉ) <input name="k2"></label><label>CVC <input name="k3"></label><button>Fizetés</button></form>
            """,
        "/login": "<form><input type=email name=email autocomplete=email><input type=password name=pw></form><form><input name=q placeholder='Search address, name, city'></form><form><input type=email name=news></form>",
        "/frame": "<body style='margin:0'><form><input name=n autocomplete=cc-number style='width:200px;height:30px'><input name=x autocomplete=cc-exp style='height:30px'><input name=c autocomplete=cc-csc></form><input id=addr autocomplete=street-address><input autocomplete=postal-code><input autocomplete=name>",
        "/thanks": "Thank you",
    ]

    @MainActor final class Runner {
        let app: AppDelegate
        var passed = 0, failed = 0
        var tab: Tab!
        var controller: BrowserWindowController!
        init(_ app: AppDelegate) { self.app = app }

        func check(_ ok: Bool, _ name: String) { if ok { passed += 1 } else { failed += 1 }; print("  \(ok ? "ok  " : "FAIL") \(name)"); fflush(stdout) }
        func finish() { print("AUTOFILL SELFTEST: \(passed) passed, \(failed) failed"); fflush(stdout); exit(failed == 0 ? 0 : 1) }
        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        func poll(_ timeout: Double = 4, _ condition: () async -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if await condition() { return true }; await sleep(0.05) }
            return await condition()
        }
        func js(_ script: String, frame: WKFrameInfo? = nil) async -> String {
            let value = try? await tab.webView?.callAsyncJavaScript(script, arguments: [:], in: frame, contentWorld: .page)
            return value.flatMap { $0 }.map { "\($0)" } ?? ""
        }
        func value(_ name: String) async -> String { await js("return document.querySelector('[name=\(name)]').value") }
        func open(_ url: URL) async {
            tab.load(url)
            _ = await poll(8) { tab.webView?.url == url && tab.webView?.isLoading == false }
            await sleep(0.2)
        }
        /// Focuses a field (off-screen windows send no focus events of their own); true when Kite offers something there.
        func offers(_ name: String, press: Bool = false) async -> Bool {
            PasswordUI.hideDropdown()
            _ = await js("const e = document.querySelector('[name=\(name)]'); document.activeElement.blur(); e.focus(); e.dispatchEvent(new FocusEvent('focusin', { bubbles: true, composed: true })); return 1")
            return await poll(1.2) { PasswordUI.isDropdownShown }
        }
        func pickFirst() async { await sleep(PasswordUI.earlyInput); _ = PasswordUI.dropdownKey("ArrowDown"); _ = PasswordUI.dropdownKey("Enter"); await sleep(0.4) }

        func shot(_ panel: NSPanel?, _ name: String) {
            guard let folder = LaunchArguments.string("KiteAutofillShots"), let view = panel?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder + "/\(name).png"))
        }

        func run() async {
            let number = "4242424242424242"
            check(SavedCard.isValid(number) && !SavedCard.isValid("4242424242424241") && !SavedCard.isValid("0000000000000000") && SavedCard.network(of: "5555555555554444") == "Mastercard", "card numbers are checked")
            check(AutofillStore.countryCode("Magyarország") == "HU" && AutofillStore.countryCode("Germany") == "DE" && AutofillStore.countryCode("hu") == "HU", "country names become codes")
            guard let server = try? SelfTestHTTPServer(route: { path in
                let page = path.split(separator: "?").first.map(String.init) ?? path
                return .init(body: Data(("<!doctype html><meta charset=utf-8><style>*{box-sizing:border-box}input,select{display:block;width:200px;height:20px}</style>" + (AutofillSelfTest.pages[page] ?? "")).utf8))
            }) else { check(false, "server"); return }
            let port = await server.start()
            let base = "http://127.0.0.1:\(port)"
            controller = app.windows.first { !$0.model.isPrivate } ?? app.openWindow(model: BrowserModel(isPrivate: false))
            tab = controller.model.newTab(url: URL(string: base + "/thanks"))
            controller.showSelectedTab()
            let store = AutofillStore.shared

            // Nothing saved: nothing offered; sending the form offers to save (card, then address).
            await open(URL(string: base + "/hu")!)
            check(await !offers("a1"), "nothing saved, nothing offered")
            _ = await js("""
                const v = { a1: 'Kovács', a2: 'Anna', a3: '1052', a4: 'Budapest', a5: 'Váci utca 1.', a6: '+36301234567', k1: '4242 4242 4242 4242', k2: '04/31', k3: '987' };
                for (const k in v) { const e = document.querySelector(`[name=${k}]`); e.value = v[k]; e.dispatchEvent(new Event('input', { bubbles: true })); }
                document.querySelector('button').click(); return 1
                """)
            check(await poll { PasswordUI.prompt is AutofillPrompt }, "after the form is sent Kite offers to save")
            shot(PasswordUI.prompt?.panel, "save-card")
            (PasswordUI.prompt as? AutofillPrompt)?.save()
            check(await poll { store.cards.count == 1 } && store.cards.first?.title == "Visa •••• 4242" && store.cards.first?.expiry == "04/31", "the card is saved (\(store.cards.first?.title ?? "-"))")
            check(await poll { PasswordUI.prompt is AutofillPrompt }, "then the address")
            shot(PasswordUI.prompt?.panel, "save-address")
            (PasswordUI.prompt as? AutofillPrompt)?.save()
            let address = store.addresses.first
            check(address?.given == "Anna" && address?.family == "Kovács" && address?.city == "Budapest" && address?.street == "Váci utca 1.", "a Hungarian form without autocomplete is understood (\(address?.summary ?? "-"))")
            if var address { address.country = "HU"; address.email = "anna@example.com"; address.company = "Kite"; store.save(address) }
            let raw = (try? JSONEncoder().encode(store.cards)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            // The code as a stored value (not a substring: a card's UUID or date may contain "987").
            let values = ((try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [[String: Any]] ?? []).flatMap { $0.values.map { "\($0)" } }
            check(!raw.contains(number) && !values.contains("987"), "what is stored with a card has neither its number nor the security code")

            // Filling a checkout.
            await open(URL(string: base + "/checkout")!)
            check(await offers("q1"), "the address is offered in a checkout")
            shot(PasswordUI.dropdownPanel, "dropdown-address")
            await pickFirst()
            let filled = [await value("q1"), await value("q2"), await value("q3"), await value("q4"), await value("q5")]
            check(filled == ["Kovács Anna", "Váci utca 1.", "1052", "Budapest", "HU"], "it fills the shipping address, family name first in Hungary (\(filled))")
            check(await value("q6") == "typed@example.com", "what was typed is kept")
            let traps = [await value("trap1"), await value("trap2"), await value("trap3")]
            check(traps == ["", "", ""], "fields the user can't see stay empty (\(traps))")
            let billing = [await value("b1"), await value("b2")]
            check(billing == ["", ""], "the billing address is left alone")
            check(await offers("c2"), "the card is offered")
            shot(PasswordUI.dropdownPanel, "dropdown-card")
            await pickFirst()
            let card = [await value("c2"), await value("c3"), await value("c4")]
            check(card == [number, "04/31", ""], "it fills the number and expiry, never the security code (\(card))")
            check(await js("return document.activeElement.name") == "c4", "and moves to the security code")
            if let webView = tab.webView { check(await AgentHooks.isMarked(webView, .secret), "agents' scripts are off on that page now") }
            _ = await js("document.querySelector('button').click(); return 1")
            await sleep(1.5)
            check(PasswordUI.prompt == nil, "a form filled with saved data offers nothing new")

            // The password bubble shares its frame with these.
            let login = PasswordSaveRequest(origin: SiteOrigin(string: base)!, username: "anna", password: "pass-1", mode: .save, webView: tab.webView)
            PasswordUI.showSavePrompt(login, controller: controller)
            shot(PasswordUI.prompt?.panel, "save-password")
            PasswordUI.prompt?.perform(NSSelectorFromString("save"))
            check(await poll { PasswordStore.shared.logins.contains { $0.username == "anna" } } && PasswordUI.prompt == nil, "the password bubble still saves and closes")
            if let saved = PasswordStore.shared.logins.first(where: { $0.username == "anna" }) { PasswordStore.shared.delete(saved) }

            // Where nothing belongs.
            await open(URL(string: base + "/login")!)
            let (signIn, search, newsletter) = (await offers("email"), await offers("q"), await offers("news"))
            check(!signIn && !search && !newsletter, "no addresses in a sign-in form, a search box or a lone email field (\(signIn) \(search) \(newsletter))")
            AutofillSettings.set("addresses", false)
            await open(URL(string: base + "/checkout")!)
            let off = await offers("q1")
            AutofillSettings.set("addresses", true)
            check(!off, "nothing is offered while the setting is off")

            await otherSiteFrame(port)

            // Settings' commands never give a card number back.
            let listed: String = await withCheckedContinuation { done in
                AutofillPage.handle("autofill.list", [:]) { value, _ in done.resume(returning: "\(value ?? "")") }
            }
            check(listed.contains("4242") && !listed.contains(number), "the settings page never gets a card number")
            if let id = store.cards.first?.id {
                store.deleteCard(id)
                check(store.cards.isEmpty, "a card can be deleted")
            }
        }

        /// A payment provider's form in a frame of another site: the card is offered (under
        /// its field), an address never is.
        func otherSiteFrame(_ port: UInt16) async {
            await open(URL(string: "http://127.0.0.1:\(port)/thanks")!)
            _ = await js("document.body.innerHTML = '<iframe src=\"http://localhost:\(port)/frame\" style=\"position:absolute;left:60px;top:90px;width:500px;height:300px;border:0\"></iframe>'; return 1")
            await sleep(1.2)
            guard let webView = tab.webView, let window = webView.window else { check(false, "a window"); return }
            let press = { (x: CGFloat, y: CGFloat) in
                PasswordUI.hideDropdown()
                window.makeFirstResponder(webView)
                AgentInput.click(webView, at: webView.convert(NSPoint(x: x, y: webView.isFlipped ? y : webView.bounds.height - y), to: nil))
            }
            press(160, 105)
            let shown = await poll(2) { PasswordUI.isDropdownShown }
            check(shown, "a card is offered in a payment provider's frame")
            if shown, let panel = PasswordUI.dropdownPanel?.frame {
                let field = window.convertToScreen(webView.convert(NSRect(x: 60, y: webView.isFlipped ? 90 : webView.bounds.height - 120, width: 200, height: 30), to: nil))
                check(abs(panel.minX - field.minX) < 3 && (abs(panel.maxY - field.minY) < 6 || abs(panel.minY - field.maxY) < 6), "right under its field (\(panel) \(field))")
                await pickFirst()
                let value = await frameValue(webView)
                check(value == "4242424242424242", "and fills it there (\(value))")
            }
            press(160, 205)
            let address = await poll(1) { PasswordUI.isDropdownShown }
            check(!address, "an address is never offered to another site's frame")
        }

        func frameValue(_ webView: WKWebView) async -> String {
            for frame in await AgentFrames.subframes(webView) where frame.info.securityOrigin.host == "localhost" {
                return await js("return document.querySelector('[name=n]').value", frame: frame.info)
            }
            return "no frame"
        }
    }
}
#endif
