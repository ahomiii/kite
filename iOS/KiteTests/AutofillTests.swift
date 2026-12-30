import XCTest
import WebKit
@testable import Kite

/// Addresses and cards (docs/autofill.md): the Mac's store and page script as iOS runs
/// them. The page cases are the Mac self-test's (Sources/Kite/Autofill/AutofillSelfTest.swift).
@MainActor
final class AutofillTests: XCTestCase {
    private let number = "4242424242424242"

    // MARK: Model

    func testCardNumbersAreChecked() {
        XCTAssertTrue(SavedCard.isValid(number))
        XCTAssertFalse(SavedCard.isValid("4242424242424241"), "check digit")
        XCTAssertFalse(SavedCard.isValid("0000000000000000"), "one repeated digit")
        XCTAssertFalse(SavedCard.isValid("42424242"), "too short")
        XCTAssertEqual(SavedCard.network(of: "5555555555554444"), "Mastercard")
        XCTAssertEqual(SavedCard.network(of: "378282246310005"), "American Express")
        XCTAssertEqual(SavedCard.network(of: number), "Visa")
        XCTAssertEqual(SavedCard.digits("4242 4242-4242 ４242"), "424242424242242", "ASCII digits only")
    }

    func testCountryNamesBecomeCodes() {
        XCTAssertEqual(AutofillStore.countryCode("Magyarország"), "HU")
        XCTAssertEqual(AutofillStore.countryCode("Germany"), "DE")
        XCTAssertEqual(AutofillStore.countryCode("hu"), "HU")
        XCTAssertEqual(AutofillStore.countryCode("Atlantis"), "")
    }

    func testExpiryInEitherOrder() {
        var card = SavedCard()
        AutofillManager.setExpiry(&card, 4, 31)
        XCTAssertEqual(card.expiry, "04/31")
        XCTAssertEqual(card.year, 2031)
        AutofillManager.setExpiry(&card, 2029, 7)
        XCTAssertEqual([card.month, card.year], [7, 2029])
        AutofillManager.setExpiry(&card, 0, 30)
        XCTAssertEqual([card.month, card.year], [7, 2029], "no month: unchanged")
        XCTAssertTrue(CardsViewController.isExpired(card, now: Date(timeIntervalSince1970: 1_900_000_000)))   // 2030
        XCTAssertFalse(CardsViewController.isExpired(card, now: Date(timeIntervalSince1970: 1_800_000_000)))  // 2027
    }

    func testNamesFollowTheCountry() {
        let hu = SavedAddress(fields: ["given": "Anna", "family": "Kovács", "country": "HU", "street": "Váci utca 1.", "city": "Budapest"])
        XCTAssertEqual(hu.name, "Kovács Anna")
        XCTAssertTrue(hu.isComplete)
        let us = SavedAddress(fields: ["given": "Alex", "family": "Morgan", "country": "US"])
        XCTAssertEqual(us.name, "Alex Morgan")
        XCTAssertFalse(us.isComplete, "no street or city")
        var split = SavedAddress(fields: ["country": "HU"])
        split.setName("Kovács Anna Mária")
        XCTAssertEqual([split.family, split.given], ["Kovács", "Anna Mária"])
        XCTAssertTrue(hu.isSamePlace(as: SavedAddress(fields: ["given": "anna", "family": "KOVÁCS", "country": "HU", "street": "Váci utca 1"])))
        XCTAssertEqual(SavedAddress(fields: ["street": String(repeating: "x", count: 400)]).street.count, 300, "long values are cut")
    }

    // MARK: Store (in memory in unit tests: no file, no keychain)

    func testCardNumberStaysOutOfTheMetadata() async throws {
        let store = AutofillStore.shared
        var card = SavedCard()
        card.name = "Anna Kovács"
        AutofillManager.setExpiry(&card, 4, 31)
        let saved = await withCheckedContinuation { done in store.save(card, number: number) { done.resume(returning: $0) } }
        XCTAssertTrue(saved)
        let stored = try XCTUnwrap(store.cards.last)
        defer { store.deleteCard(stored.id) }
        XCTAssertEqual(stored.title, "Visa •••• 4242")
        XCTAssertEqual(stored.expiry, "04/31")
        let raw = String(decoding: try JSONEncoder().encode(store.cards), as: UTF8.self)
        XCTAssertFalse(raw.contains(number), "only the last four digits are kept with the card")
        let read = await withCheckedContinuation { done in store.number(of: stored, context: nil) { done.resume(returning: $0) } }
        XCTAssertEqual(read, number)

        // A new number is a new keychain item; the old one goes.
        let replaced = await withCheckedContinuation { done in store.save(stored, number: "5555555555554444") { done.resume(returning: $0) } }
        XCTAssertTrue(replaced)
        XCTAssertFalse(store.cards.contains { $0.id == stored.id })
        let updated = try XCTUnwrap(store.cards.last)
        defer { store.deleteCard(updated.id) }
        XCTAssertEqual(updated.title, "Mastercard •••• 4444")
        XCTAssertEqual(updated.name, "Anna Kovács")
    }

    func testAddressesSaveAndDelete() {
        let store = AutofillStore.shared
        let address = SavedAddress(fields: ["given": "Alex", "family": "Morgan", "street": "1 Main St", "city": "Springfield"])
        XCTAssertTrue(store.save(address))
        var edited = address
        edited.city = "Shelbyville"
        XCTAssertTrue(store.save(edited))
        XCTAssertEqual(store.addresses.filter { $0.id == address.id }.map(\.city), ["Shelbyville"], "saving by id replaces")
        store.deleteAddress(address.id)
        XCTAssertFalse(store.addresses.contains { $0.id == address.id })
    }

    // MARK: Page script (the Mac's, as iOS patches it, in an isolated world)

    private final class Recorder: NSObject, WKScriptMessageHandlerWithReply {
        var messages: [[String: Any]] = []
        var onMessage: (([String: Any]) -> Void)?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
            let body = message.body as? [String: Any] ?? [:]
            messages.append(body)
            onMessage?(body)
            replyHandler(body["t"] as? String == "focus" ? true : nil, nil)
        }
        func count(_ type: String) -> Int { messages.filter { $0["t"] as? String == type }.count }
    }

    private let world = WKContentWorld.world(name: "KiteAutofillTest")

    private func scriptedWebView(passwords: Bool = false) -> (WKWebView, Recorder) {
        let configuration = WKWebViewConfiguration()
        let recorder = Recorder()
        let controller = configuration.userContentController
        if passwords {
            controller.addUserScript(WKUserScript(source: PasswordScript.source(capture: false, test: false),
                                                  injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: world))
            controller.addScriptMessageHandler(Recorder(), contentWorld: world, name: "kitePasswords")
        }
        controller.addUserScript(WKUserScript(source: AutofillManager.source, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: world))
        controller.addScriptMessageHandler(recorder, contentWorld: world, name: "kiteAutofill")
        return (WKWebViewHarness.make(configuration: configuration), recorder)
    }

    private static let style = "<!doctype html><meta charset=utf-8><style>*{box-sizing:border-box}input,select{display:block;width:200px;height:20px}</style>"
    private static let checkout = style + """
        <form action="/thanks"><input name="q1" autocomplete="shipping name"><input autocomplete="shipping street-address" name="q2">
        <input autocomplete="shipping postal-code" name="q3"><input autocomplete="shipping address-level2" name="q4">
        <select autocomplete="shipping country" name="q5"><option value="">-<option value="DE">Germany<option value="HU">Hungary</select>
        <input autocomplete="shipping email" name="q6" value="typed@example.com">
        <input autocomplete="shipping tel" name="trap1" style="opacity:0"><input autocomplete="shipping organization" name="trap2" style="position:absolute;left:-5000px">
        <div style="opacity:0"><input autocomplete="shipping family-name" name="trap3"></div>
        <input autocomplete="billing name" name="b1"><input autocomplete="billing street-address" name="b2"><input autocomplete="billing postal-code" name="b3">
        <input autocomplete="cc-name" name="c1"><input autocomplete="cc-number" name="c2"><input autocomplete="cc-exp" name="c3" placeholder="MM / YY"><input autocomplete="cc-csc" name="c4">
        <button>Pay</button></form>
        """
    private static let hungarian = style + """
        <form action="/thanks"><label>Vezetéknév <input name="a1"></label><label>Keresztnév <input name="a2"></label><label>Irányítószám <input name="a3"></label>
        <label>Város <input name="a4"></label><label>Utca, házszám <input name="a5"></label><label>Telefonszám <input name="a6"></label>
        <label>Kártyaszám <input name="k1"></label><label>Lejárat (HH/ÉÉ) <input name="k2"></label><label>CVC <input name="k3"></label><button>Fizetés</button></form>
        <script>document.forms[0].addEventListener('submit', e => e.preventDefault());</script>
        """
    private static let login = style + """
        <form><input type=email name=email autocomplete=email><input type=password name=pw></form>
        <form><input name=q placeholder='Search address, name, city'></form><form><input type=email name=news></form>
        """

    private func js(_ webView: WKWebView, _ script: String) async throws -> Any? {
        try await webView.callAsyncJavaScript(script, contentWorld: .page)
    }

    private func value(_ webView: WKWebView, _ name: String) async throws -> String {
        try await js(webView, "return document.querySelector('[name=\(name)]').value") as? String ?? "?"
    }

    /// Focuses a field the way the Mac self-test does; true when the script asks to offer something.
    private func offers(_ webView: WKWebView, _ recorder: Recorder, _ name: String) async throws -> Bool {
        let before = recorder.count("focus")
        _ = try await js(webView, "const e = document.querySelector('[name=\(name)]'); document.activeElement.blur(); e.focus(); e.dispatchEvent(new FocusEvent('focusin', { bubbles: true, composed: true })); return 1")
        for _ in 0..<20 where recorder.count("focus") == before { try await Task.sleep(nanoseconds: 25_000_000) }
        return recorder.count("focus") > before
    }

    private func fill(_ webView: WKWebView, origin: String = "https://shop.example", card: Bool, _ values: [String: Any]) async throws -> Bool {
        try await webView.callAsyncJavaScript("return window.__kiteAf.fill(o, c, v)", arguments: ["o": origin, "c": card, "v": values], contentWorld: world) as? Bool ?? false
    }

    func testTheKeyboardDoesNotCloseTheBar() async throws {
        XCTAssertFalse(AutofillManager.source.contains("addEventListener('scroll', close"), "the iOS patch still applies to the Mac's script")
        XCTAssertFalse(AutofillManager.source.contains("addEventListener('resize', close"))
        XCTAssertTrue(AutofillManager.source.contains("removeEventListener('scroll', close, true)"), "the rest of the script is untouched")
        let (webView, recorder) = scriptedWebView()
        try await WKWebViewHarness.load(Self.checkout, baseURL: URL(string: "https://shop.example/")!, in: webView)
        let offered = try await offers(webView, recorder, "q1")
        XCTAssertTrue(offered)
        _ = try await js(webView, "dispatchEvent(new Event('resize')); dispatchEvent(new Event('scroll')); return 1")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(recorder.count("hide"), 0)
    }

    func testFillsAShippingAddress() async throws {
        let (webView, recorder) = scriptedWebView()
        try await WKWebViewHarness.load(Self.checkout, baseURL: URL(string: "https://shop.example/")!, in: webView)
        let offered = try await offers(webView, recorder, "q1")
        XCTAssertTrue(offered, "the address is offered in a checkout")
        XCTAssertEqual(recorder.messages.last { $0["t"] as? String == "focus" }?["card"] as? Bool, false)
        let address = SavedAddress(fields: ["given": "Anna", "family": "Kovács", "street": "Váci utca 1.", "postal": "1052", "city": "Budapest",
                                            "country": "HU", "email": "anna@example.com"])
        let wrongSite = try await fill(webView, origin: "https://evil.example", card: false, address.fields)
        XCTAssertFalse(wrongSite, "only the frame's own origin")
        let filled = try await fill(webView, card: false, address.fields)
        XCTAssertTrue(filled)
        var values: [String] = []
        for name in ["q1", "q2", "q3", "q4", "q5"] { values.append(try await value(webView, name)) }
        XCTAssertEqual(values, ["Kovács Anna", "Váci utca 1.", "1052", "Budapest", "HU"], "family name first in Hungary")
        let typed = try await value(webView, "q6")
        XCTAssertEqual(typed, "typed@example.com", "what was typed is kept")
        var traps: [String] = []
        for name in ["trap1", "trap2", "trap3", "b1", "b2"] { traps.append(try await value(webView, name)) }
        XCTAssertEqual(traps, ["", "", "", "", ""], "fields the user can't see, and the billing address, stay empty")
    }

    func testFillsACardButNeverTheSecurityCode() async throws {
        let (webView, recorder) = scriptedWebView()
        try await WKWebViewHarness.load(Self.checkout, baseURL: URL(string: "https://shop.example/")!, in: webView)
        let offered = try await offers(webView, recorder, "c2")
        XCTAssertTrue(offered)
        let focus = try XCTUnwrap(recorder.messages.last { $0["t"] as? String == "focus" })
        XCTAssertEqual(focus["card"] as? Bool, true)
        XCTAssertEqual(focus["number"] as? Bool, true)
        let filled = try await fill(webView, card: true, ["number": number, "name": "Anna Kovács", "month": 4, "year": 2031])
        XCTAssertTrue(filled)
        var values: [String] = []
        for name in ["c1", "c2", "c3", "c4"] { values.append(try await value(webView, name)) }
        XCTAssertEqual(values, ["Anna Kovács", number, "04/31", ""])
        let active = try await js(webView, "return document.activeElement.name") as? String
        XCTAssertEqual(active, "c4", "the security code is the one left to type")
        let codeOffered = try await offers(webView, recorder, "c4")
        XCTAssertFalse(codeOffered, "nothing is offered in the security code field")
    }

    /// The shared page script (Sources/Kite/Autofill/AutofillScript.swift, the Mac's Speedometer
    /// fix): a form is read only when one of its address or card fields changed (typed, picked,
    /// an input event). Values set by a page's own script, an Enter or a button click alone,
    /// read nothing (TodoMVC-style pages ran 2 to 4 times slower when every click read the form).
    func testAFormNobodyEditedIsNotRead() async throws {
        let (webView, recorder) = scriptedWebView()
        try await WKWebViewHarness.load(Self.hungarian, baseURL: URL(string: "https://shop.example/")!, in: webView)
        _ = try await js(webView, """
            const v = { a1: 'Kovács', a2: 'Anna', a3: '1052', a4: 'Budapest', a5: 'Váci utca 1.', k1: '4242 4242 4242 4242', k2: '04/31' };
            for (const k in v) document.querySelector(`[name=${k}]`).value = v[k];
            document.querySelector('button').click(); return 1
            """)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(recorder.messages.contains { $0["t"] as? String == "submit" }, "set by script, never edited: not read")
    }

    func testASentFormIsReadForSaving() async throws {
        let (webView, recorder) = scriptedWebView()
        let sent = expectation(description: "submit")
        recorder.onMessage = { if $0["t"] as? String == "submit" { sent.fulfill() } }
        try await WKWebViewHarness.load(Self.hungarian, baseURL: URL(string: "https://shop.example/")!, in: webView)
        _ = try await js(webView, """
            const v = { a1: 'Kovács', a2: 'Anna', a3: '1052', a4: 'Budapest', a5: 'Váci utca 1.', a6: '+36301234567', k1: '4242 4242 4242 4242', k2: '04/31', k3: '987' };
            for (const k in v) { const e = document.querySelector(`[name=${k}]`); e.value = v[k]; e.dispatchEvent(new Event('input', { bubbles: true })); }
            document.querySelector('button').click(); return 1
            """)
        await fulfillment(of: [sent], timeout: 5)
        let body = try XCTUnwrap(recorder.messages.last { $0["t"] as? String == "submit" })
        XCTAssertFalse("\(body)".contains("987"), "the security code never leaves the page")
        var submission = AutofillManager.Submission()
        submission.add(body, addresses: true, cards: true)
        let address = try XCTUnwrap(submission.address, "a Hungarian form without autocomplete is understood")
        XCTAssertEqual([address.given, address.family, address.postal, address.city, address.street, address.phone],
                       ["Anna", "Kovács", "1052", "Budapest", "Váci utca 1.", "+36301234567"])
        XCTAssertEqual(submission.number, number)
        XCTAssertEqual(submission.card.title, "Visa •••• 4242")
        XCTAssertEqual(submission.card.expiry, "04/31")

        var addressesOff = AutofillManager.Submission()
        addressesOff.add(body, addresses: false, cards: true)
        XCTAssertNil(addressesOff.address, "a setting that is off saves nothing")
    }

    func testNothingOfferedInSignInFormsSearchOrNewsletterFields() async throws {
        let (webView, recorder) = scriptedWebView(passwords: true)
        try await WKWebViewHarness.load(Self.login, baseURL: URL(string: "https://shop.example/")!, in: webView)
        for name in ["email", "q", "news"] {
            let offered = try await offers(webView, recorder, name)
            XCTAssertFalse(offered, name)
        }
    }

    // MARK: Fields the user can't see (security review, finding 3)

    private static let newsletter = style + """
        <form action="/thanks"><input autocomplete="shipping name" name="n1"><input type=email autocomplete="shipping email" name="n2">
        <input autocomplete="shipping tel" name="t1" style="opacity:0.01">
        <div style="opacity:0.3"><div style="opacity:0.2"><input autocomplete="shipping country" name="t2"></div></div>
        <div style="height:0;overflow:hidden"><input autocomplete="shipping street-address" name="t3"></div>
        <div style="width:200px;height:40px;overflow:hidden;position:relative"><input autocomplete="shipping address-line2" name="t4" style="position:absolute;top:60px"></div>
        <input autocomplete="shipping postal-code" name="t5" style="height:10px">
        <div style="position:relative"><input autocomplete="shipping address-level2" name="t6">
          <div style="position:absolute;left:0;top:0;width:220px;height:20px;background:#fff"></div></div>
        <div style="height:5000px"></div><input autocomplete="shipping organization" name="t7"></form>
        """
    private static let longForm = style + """
        <form action="/thanks"><div style="position:relative"><label for="l1" style="position:absolute;left:0;top:0;width:200px;font-size:10px">Full name</label>
        <input id="l1" autocomplete="shipping name" name="l1"></div><div style="height:300px"></div>
        <input autocomplete="shipping street-address" name="l2"><div style="height:300px"></div><input autocomplete="shipping postal-code" name="l3">
        <div style="height:300px"></div><input autocomplete="shipping address-level2" name="l4"><div style="height:300px"></div>
        <input autocomplete="shipping tel" name="l5"></form>
        """

    func testHiddenClippedCoveredAndFarFieldsStayEmpty() async throws {
        let (webView, recorder) = scriptedWebView()
        try await WKWebViewHarness.load(Self.newsletter, baseURL: URL(string: "https://news.example/")!, in: webView)
        let offered = try await offers(webView, recorder, "n1")
        XCTAssertTrue(offered, "name and email are offered")
        let address = SavedAddress(fields: ["given": "Anna", "family": "Kovács", "street": "Váci utca 1.\n2nd floor", "postal": "1052",
                                            "city": "Budapest", "country": "HU", "email": "anna@example.com", "tel": "+36301234567",
                                            "org": "Kite"])
        let filled = try await fill(webView, origin: "https://news.example", card: false, address.fields)
        XCTAssertTrue(filled)
        let shownValues = [try await value(webView, "n1"), try await value(webView, "n2")]
        XCTAssertEqual(shownValues, ["Kovács Anna", "anna@example.com"])
        for (name, why) in [("t1", "opacity 0.01"), ("t2", "opacity 0.06 through its ancestors"), ("t3", "clipped to nothing"),
                            ("t4", "clipped out of its box"), ("t5", "10 px tall"), ("t6", "covered"), ("t7", "5000 px below the form")] {
            let trapped = try await value(webView, name)
            XCTAssertEqual(trapped, "", "\(why): not filled")
        }
    }

    func testALongFormFillsCompletely() async throws {
        let (webView, recorder) = scriptedWebView()
        try await WKWebViewHarness.load(Self.longForm, baseURL: URL(string: "https://shop.example/")!, in: webView)
        let offered = try await offers(webView, recorder, "l1")
        XCTAssertTrue(offered, "a field with its label drawn over it")
        let address = SavedAddress(fields: ["given": "Anna", "family": "Kovács", "street": "Váci utca 1.", "postal": "1052", "city": "Budapest",
                                            "country": "HU", "tel": "+36301234567"])
        let filled = try await fill(webView, card: false, address.fields)
        XCTAssertTrue(filled)
        var values: [String] = []
        for name in ["l1", "l2", "l3", "l4", "l5"] { values.append(try await value(webView, name)) }
        XCTAssertEqual(values, ["Kovács Anna", "Váci utca 1.", "1052", "Budapest", "+36301234567"], "fields below the screen fill too")
    }
}
