import XCTest
import Network

/// Screenshots of the features ported from the Mac (page source, cookies and site data,
/// the new settings rows, page menu entries, paused downloads, Home Screen quick actions)
/// for design review, iPhone and iPad, light and dark. Scenarios: Features/WebFeatures.swift.
final class WebPortUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = .light
    }

    private var device: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "pad" : "phone"
    }

    private func shot(_ name: String) {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: ScreenshotTests.shotsDirectory.appendingPathComponent("\(device)-\(name).png"))
    }

    @discardableResult
    private func launch(_ scenario: String, dark: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-restoreTabs", "NO", "-KiteScenario", scenario] + (dark ? ["-KiteScenarioDark", "YES"] : [])
        app.launch()
        return app
    }

    func testPageSource() {
        for dark in [false, true] {
            let app = launch("page-source", dark: dark)
            XCTAssertTrue(app.navigationBars["Page Source"].waitForExistence(timeout: 15))
            XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 10))
            sleep(1)
            shot(dark ? "page-source-dark" : "page-source")
            app.terminate()
        }
    }

    func testSiteData() {
        let app = launch("site-data")
        XCTAssertTrue(app.navigationBars["Cookies and Site Data"].waitForExistence(timeout: 15))
        let listed = app.staticTexts["github.com"].waitForExistence(timeout: 30)
        sleep(1)
        shot("site-data")
        XCTAssertTrue(listed)
        XCTAssertTrue(app.staticTexts["Remove All Website Data"].exists)
        app.staticTexts["Remove All Website Data"].tap()
        XCTAssertTrue(app.buttons["Remove All"].waitForExistence(timeout: 5))
        shot("site-data-remove-all")
    }

    func testPageMenu() {
        for dark in [false, true] {
            let app = launch("article", dark: dark)
            openPageMenu(app)
            XCTAssertTrue(app.buttons["View Page Source"].waitForExistence(timeout: 5))
            sleep(1)
            shot(dark ? "page-menu-dark" : "page-menu")
            // The lower groups: the site, saving, downloads.
            for _ in 0..<4 where !app.buttons["Add to Reading List"].isHittable { app.collectionViews.firstMatch.swipeUp() }
            sleep(1)
            shot(dark ? "page-menu-lower-dark" : "page-menu-lower")
            app.terminate()
        }
    }

    /// The page menu button of whichever chrome the window has (iPad chrome on wide windows).
    private func openPageMenu(_ app: XCUIApplication) {
        let phone = app.buttons["pageMenu"], pad = app.buttons["pageMenuButton"]
        XCTAssertTrue(phone.waitForExistence(timeout: 15) || pad.exists)
        sleep(2)
        (pad.exists ? pad : phone).tap()
    }

    /// iPhone in landscape (and the Duo's inner display) get the iPad chrome.
    func testLandscape() throws {
        try XCTSkipIf(device == "pad")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = launch("article")
        openPageMenu(app)
        XCTAssertTrue(app.buttons["View Page Source"].waitForExistence(timeout: 5))
        sleep(1)
        shot("landscape-page-menu")
        app.buttons["View Page Source"].tap()
        XCTAssertTrue(app.navigationBars["Page Source"].waitForExistence(timeout: 10))
        sleep(2)
        shot("landscape-page-source")
    }

    func testSettingsRows() {
        let app = launch("settings")
        XCTAssertTrue(app.staticTexts["Appearance"].waitForExistence(timeout: 15))
        sleep(1)
        shot("settings-top")
        // Appearance ▸ Dark applies to the window at once; back to System afterwards.
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Appearance'")).firstMatch.tap()
        XCTAssertTrue(app.buttons["Dark"].waitForExistence(timeout: 5))
        app.buttons["Dark"].tap()
        sleep(1)
        shot("settings-dark-appearance")
        for _ in 0..<12 where !app.staticTexts["Web Inspector"].isHittable { app.swipeUp() }
        sleep(1)
        shot("settings-advanced-dark")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Appearance'")).firstMatch.tap()
        for _ in 0..<12 where !app.staticTexts["Appearance"].isHittable { app.swipeDown() }
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Appearance'")).firstMatch.tap()
        XCTAssertTrue(app.buttons["System"].waitForExistence(timeout: 5))
        app.buttons["System"].tap()
        for _ in 0..<12 where !app.staticTexts["Close Tabs"].isHittable { app.swipeUp() }
        sleep(1)
        shot("settings-tabs")
        for _ in 0..<12 where !app.staticTexts["Send Global Privacy Control"].isHittable { app.swipeUp() }
        sleep(1)
        shot("settings-privacy")
        for _ in 0..<12 where !app.staticTexts["Cookies and Site Data"].isHittable { app.swipeUp() }
        sleep(1)
        shot("settings-site-data-row")
    }

    func testPausedDownload() {
        let app = launch("downloads-paused")
        XCTAssertTrue(app.buttons["Resume download"].waitForExistence(timeout: 15))
        sleep(1)
        shot("downloads-paused")
    }

    func testQuickActions() throws {
        launch("article").terminate()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCUIDevice.shared.press(.home)
        var icon = springboard.icons["Kite"]
        for _ in 0..<4 where !(icon.exists && icon.isHittable) { springboard.swipeLeft() }
        if !(icon.exists && icon.isHittable) {
            // Not on a Home Screen page: find it with Search, where the same menu opens.
            XCUIDevice.shared.press(.home)
            springboard.swipeDown()
            let search = springboard.searchFields.firstMatch
            try XCTSkipUnless(search.waitForExistence(timeout: 5), "Search didn't open on this Home Screen")
            search.tap()
            search.typeText("Kite")
            icon = springboard.icons["Kite"].exists ? springboard.icons["Kite"] : springboard.cells.containing(.staticText, identifier: "Kite").firstMatch
            _ = icon.waitForExistence(timeout: 5)
        }
        try XCTSkipUnless(icon.exists && icon.isHittable, "Kite isn't on a Home Screen page or in Search")
        icon.press(forDuration: 1.3)
        let shown = springboard.buttons["New Private Tab"].waitForExistence(timeout: 5)
        sleep(1)
        shot("quick-actions")
        XCTAssertTrue(shown)
        XCUIDevice.shared.press(.home)
    }

    /// Measurement, not a check: a 30 MB download paced at 1 MB/s, the app sent to the Home
    /// Screen after 3 s; prints how far the server got while the app was in the background.
    func testDownloadInBackground() throws {
        let server = try PacedServer(size: 30 << 20, chunk: 256 << 10, interval: 0.25)
        let app = XCUIApplication()
        app.launchArguments += ["-restoreTabs", "NO", "-KiteScenario", "open", "-KiteScenarioURL", "http://127.0.0.1:\(server.port)/big.bin"]
        app.launch()
        XCTAssertTrue(server.started.wait(timeout: .now() + 20) == .success, "download started")
        sleep(3)
        XCUIDevice.shared.press(.home)
        let background = Date()
        for second in stride(from: 5, through: 60, by: 5) {
            sleep(5)
            print("bg-measure t=\(second)s sent=\(server.sent >> 20) MB done=\(server.done)")
            if server.done { break }
        }
        print("bg-measure result sent=\(server.sent >> 20) of \(server.size >> 20) MB, done=\(server.done), after \(Int(Date().timeIntervalSince(background))) s in background")
        app.activate()
        server.stop()
    }
}

/// Serves one file slowly (a chunk per interval) and counts what the socket accepted.
private final class PacedServer: @unchecked Sendable {
    let size: Int, chunk: Int, interval: TimeInterval
    let started = DispatchSemaphore(value: 0)
    private let listener: NWListener
    private let queue = DispatchQueue(label: "paced")
    private let lock = NSLock()
    private var _sent = 0, _done = false
    var sent: Int { lock.withLock { _sent } }
    var done: Bool { lock.withLock { _done } }
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    init(size: Int, chunk: Int, interval: TimeInterval) throws {
        self.size = size; self.chunk = chunk; self.interval = interval
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
    }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let request = data.map({ String(decoding: $0, as: UTF8.self) }), request.hasPrefix("GET /big.bin") else {
                connection.cancel(); return
            }
            let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(self.size)\r\nContent-Disposition: attachment; filename=big.bin\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            self.started.signal()
            self.send(on: connection, offset: 0)
        }
    }

    private func send(on connection: NWConnection, offset: Int) {
        guard offset < size else {
            lock.withLock { _done = true }
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let count = min(chunk, size - offset)
        connection.send(content: Data(repeating: 7, count: count), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { return }
            self.lock.withLock { self._sent = offset + count }
            self.queue.asyncAfter(deadline: .now() + self.interval) { self.send(on: connection, offset: offset + count) }
        })
    }
}

