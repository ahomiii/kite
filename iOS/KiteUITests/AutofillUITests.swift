import XCTest
import Network

/// Address and card autofill, end to end on loopback pages (the app's stores are in memory:
/// -KiteUITestData seeds two addresses and a Visa card), plus the screens and banners, light
/// and dark. Screenshots go to KITE_SHOTS for design review.
final class AutofillUITests: XCTestCase {
    private var server: AutofillPageServer!
    private var base = ""

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = try AutofillPageServer(pages: Self.pages)
        base = "http://127.0.0.1:\(try XCTUnwrap(server.waitForPort()))"
    }

    override func tearDown() { server?.stop() }

    /// "pad", "phone", or "duo-outer" / "duo-inner" on the folding iPhone (by the window's width).
    private var device: String {
        if UIDevice.current.userInterfaceIdiom == .pad { return "pad" }
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.contains("Duo") == true else { return "phone" }
        let size = XCUIApplication().windows.firstMatch.frame.size
        return min(size.width, size.height) > 600 ? "duo-inner" : "duo-outer"
    }

    private func shot(_ name: String, dark: Bool = false) {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: ScreenshotTests.shotsDirectory.appendingPathComponent("autofill-\(device)-\(name)-\(dark ? "dark" : "light").png"))
    }

    @discardableResult
    private func launch(page: String? = nil, panel: String? = nil, dark: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-restoreTabs", "NO", "-KiteUITestData", "YES", "-KiteAppearance", dark ? "dark" : "light"]
        if let page { app.launchArguments += ["-KiteTestURLs", base + page] }
        if let panel { app.launchArguments += ["-KiteOpenPanel", panel] }
        app.launch()
        return app
    }

    private func field(_ app: XCUIApplication, _ index: Int) -> XCUIElement {
        app.webViews.firstMatch.textFields.element(boundBy: index)
    }

    // MARK: Filling

    func testCheckoutFillsAddressAndCard() {
        for dark in [false, true] {
            let app = launch(page: "/checkout", dark: dark)
            let name = field(app, 0)
            XCTAssertTrue(name.waitForExistence(timeout: 15))
            name.tap()
            let bar = app.otherElements["autofillBar"]
            XCTAssertTrue(bar.waitForExistence(timeout: 5), "the bar above the keyboard offers the saved addresses")
            sleep(1)
            shot("bar-address", dark: dark)
            // The bottom bar went under the keyboard (with a hardware keyboard there is only
            // WebKit's form bar, which posts no keyboard notification: the bar stays), and the
            // bar keeps clear of the iPhone Duo's sensor column.
            let window = app.windows.firstMatch.frame
            let keyboard = app.keyboards.firstMatch
            let softwareKeyboard = keyboard.exists && keyboard.frame.minY < window.maxY - 150
            if softwareKeyboard, app.buttons["addressPill"].exists {
                XCTAssertFalse(app.buttons["addressPill"].isHittable, "the bottom bar gave way")
            }
            XCTAssertLessThanOrEqual(bar.frame.maxX, window.maxX - (device == "duo-outer" ? 84 : 8), "the bar clears the side")
            if dark { app.terminate(); continue }
            app.buttons["Fill address of Alex Morgan"].tap()
            XCTAssertTrue(waitForValue(field(app, 0), "Alex Morgan"))
            XCTAssertEqual(field(app, 3).value as? String, "Cupertino")
            XCTAssertEqual(field(app, 4).value as? String, "alex@example.com")

            let card = field(app, 5)
            // On a small screen the card field sits under the keyboard: put the keyboard away first.
            let done = app.buttons["Done"].firstMatch
            if done.exists { done.tap(); sleep(1) }
            card.tap()
            XCTAssertTrue(app.buttons["Fill Visa card ending in 4242"].waitForExistence(timeout: 5))
            sleep(1)
            shot("bar-card", dark: dark)
            app.buttons["Fill Visa card ending in 4242"].tap()
            XCTAssertTrue(waitForValue(field(app, 5), "4242424242424242"), "the card number, after Face ID (none in UI tests)")
            XCTAssertEqual(field(app, 7).value as? String, "04/31")
            let code = field(app, 8).value as? String ?? ""
            XCTAssertFalse(code.contains("4"), "the security code stays empty")
            sleep(1)
            shot("filled", dark: dark)
            app.terminate()
        }
    }

    func testPaymentFrameGetsCardsNeverAddresses() {
        let app = launch(page: "/provider")
        let frame = app.webViews.firstMatch
        let number = frame.textFields["Card number"]
        XCTAssertTrue(number.waitForExistence(timeout: 15))
        number.tap()
        let offer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Fill Visa card ending in 4242 for localhost'")).firstMatch
        XCTAssertTrue(offer.waitForExistence(timeout: 5), "a card for another site's frame names that site")
        sleep(1)
        shot("bar-frame")
        frame.textFields["Street"].tap()
        sleep(2)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Fill address'")).firstMatch.exists,
                       "never an address in another site's frame")
    }

    // MARK: Saving

    func testSentAddressIsOfferedForSaving() {
        let app = launch(page: "/address")
        let first = field(app, 0)
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        for (index, text) in ["Maria", "Rossi", "Via Roma 12", "Milano", "20121"].enumerated() {
            field(app, index).tap()
            field(app, index).typeText(text)
        }
        app.webViews.firstMatch.buttons["Continue"].tap()
        let banner = app.otherElements["saveAutofillBanner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10), "after the form was sent and the page moved on")
        sleep(1)
        shot("save-address")
        banner.buttons["Save"].tap()
        app.terminate()
    }

    func testSaveBannersLightAndDark() {
        for dark in [false, true] {
            let app = launch(panel: "cardPrompt", dark: dark)
            XCTAssertTrue(app.otherElements["saveAutofillBanner"].waitForExistence(timeout: 10))
            sleep(1)
            shot("save-card", dark: dark)
            app.terminate()
        }
    }

    // MARK: Screens

    func testAddressListAndEditor() {
        for dark in [false, true] {
            let app = launch(panel: "addresses", dark: dark)
            let table = app.tables["addressesTable"]
            XCTAssertTrue(table.staticTexts["Alex Morgan"].waitForExistence(timeout: 10))
            sleep(1)
            shot("addresses", dark: dark)
            table.staticTexts["Kovács Anna"].tap()   // family name first: a Hungarian address
            XCTAssertTrue(app.navigationBars["Edit Address"].waitForExistence(timeout: 5))
            sleep(1)
            shot("address-editor", dark: dark)
            app.terminate()
        }
    }

    func testCardListAndEditor() {
        for dark in [false, true] {
            let app = launch(panel: "cards", dark: dark)
            let table = app.tables["cardsTable"]
            XCTAssertTrue(table.staticTexts["Visa •••• 4242"].waitForExistence(timeout: 10))
            sleep(1)
            shot("cards", dark: dark)
            if dark { app.terminate(); continue }
            app.buttons["Add Card"].firstMatch.tap()
            XCTAssertTrue(app.navigationBars["New Card"].waitForExistence(timeout: 5))
            let save = app.navigationBars["New Card"].buttons["Save"]
            XCTAssertFalse(save.isEnabled)
            let number = app.textFields["Card Number"]
            number.tap()
            number.typeText("5555555555554444")
            XCTAssertEqual(number.value as? String, "5555 5555 5555 4444", "grouped as typed")
            XCTAssertTrue(save.isEnabled)
            app.textFields["Expires"].tap()
            sleep(1)
            shot("card-editor", dark: dark)
            save.tap()
            XCTAssertTrue(table.staticTexts["Mastercard •••• 4444"].waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    // MARK: Passwords CSV

    /// Export: the menu, Face ID (none in UI tests), the warning, then the Files picker with
    /// "Kite Passwords" ready to save. The file's contents and the import are PasswordCSVTests'.
    func testPasswordExportReachesFiles() {
        let app = launch(panel: "passwords")
        XCTAssertTrue(app.tables["passwordsTable"].staticTexts["github.com"].waitForExistence(timeout: 10))
        app.buttons["More"].firstMatch.tap()   // on the Duo's outer display the bar buttons sit in a side column
        XCTAssertTrue(app.buttons["Import Passwords…"].waitForExistence(timeout: 5))
        sleep(1)
        shot("passwords-menu")
        app.buttons["Export Passwords…"].tap()
        XCTAssertTrue(app.alerts["Export Passwords?"].waitForExistence(timeout: 5))
        shot("export-warning")
        app.alerts.buttons["Export"].tap()
        let save = app.buttons.matching(NSPredicate(format: "label IN {'Move', 'Save'}")).firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 10), "the Files picker")
        sleep(1)
        shot("export-picker")
    }

    // MARK: Pages

    private func waitForValue(_ element: XCUIElement, _ value: String, timeout: TimeInterval = 5) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if element.value as? String == value { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return element.value as? String == value
    }

    private static let style = """
        <!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1">
        <style>body{font:16px -apple-system,sans-serif;margin:20px auto;padding:0 20px;max-width:520px}label{display:block;margin:10px 0 4px;color:#555;font-size:14px}
        input,select{width:100%;box-sizing:border-box;font-size:17px;padding:10px;border:1px solid #ccc;border-radius:8px}.row{display:flex;gap:10px}.row>div{flex:1}
        button{margin-top:18px;width:100%;padding:14px;font-size:17px;border:0;border-radius:10px;background:#111;color:#fff}iframe{width:100%;height:330px;border:1px solid #ccc;border-radius:10px}</style>
        """

    private static let pages: [String: (Int) -> String] = [
        "/checkout": { _ in style + """
            <title>Checkout</title><h1>Checkout</h1><form action="/thanks">
            <label>Full name</label><input autocomplete="shipping name">
            <label>Address</label><input autocomplete="shipping street-address">
            <div class=row><div><label>ZIP</label><input autocomplete="shipping postal-code"></div><div><label>City</label><input autocomplete="shipping address-level2"></div></div>
            <label>Country</label><select autocomplete="shipping country"><option value="">Choose…<option value="US">United States<option value="HU">Hungary</select>
            <label>Email</label><input autocomplete="email" type="email">
            <label>Card number</label><input autocomplete="cc-number" inputmode="numeric">
            <label>Name on card</label><input autocomplete="cc-name">
            <div class=row><div><label>Expiry</label><input autocomplete="cc-exp" placeholder="MM / YY"></div><div><label>CVC</label><input autocomplete="cc-csc"></div></div>
            <button>Pay</button></form>
            """ },
        "/address": { _ in style + """
            <title>Delivery</title><h1>Where should we deliver?</h1><form action="/thanks">
            <label for=f>First name</label><input id=f name=firstName><label for=l>Last name</label><input id=l name=lastName>
            <label for=s>Street address</label><input id=s name=address1><label for=c>City</label><input id=c name=city>
            <label for=z>Postal code</label><input id=z name=zip><button>Continue</button></form>
            """ },
        "/provider": { port in style + """
            <title>Pay</title><h1>Pay</h1><iframe src="http://localhost:\(port)/frame"></iframe>
            """ },
        "/frame": { _ in style + """
            <form><input autocomplete=cc-number placeholder="Card number"><input autocomplete=cc-exp placeholder="MM / YY"><input autocomplete=cc-csc placeholder="CVC"></form>
            <input autocomplete=street-address placeholder="Street"><input autocomplete=postal-code placeholder="ZIP"><input autocomplete=name placeholder="Name">
            """ },
        "/thanks": { _ in style + "<title>Thanks</title><h1>Thank you!</h1>" },
    ]
}

/// Serves the pages above on 127.0.0.1 (also reached as "localhost": another site).
final class AutofillPageServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "autofill-pages")
    private let pages: [String: (Int) -> String]

    init(pages: [String: (Int) -> String]) throws {
        self.pages = pages
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
        listener.start(queue: queue)
    }

    func waitForPort() -> UInt16? {
        for _ in 0..<100 {
            if let port = listener.port?.rawValue, port != 0 { return port }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    func stop() { listener.cancel() }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else { connection.cancel(); return }
            let target = request.components(separatedBy: "\r\n").first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let path = String(target.split(separator: "?").first ?? "/")
            let body = self.pages[path].map { $0(Int(self.listener.port?.rawValue ?? 0)) } ?? "Not found"
            let response = "HTTP/1.1 \(self.pages[path] == nil ? "404 Not Found" : "200 OK")\r\nContent-Type: text/html; charset=utf-8\r\n"
                + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
