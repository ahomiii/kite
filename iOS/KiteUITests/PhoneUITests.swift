import XCTest

/// iPhone UI: the start page, the bottom bar (expanded / collapsed), editing with
/// suggestions, the tab overview, private browsing, the top layout, tab swiping and the
/// chrome a wide window gets. Pages are data: URLs (no network). Screenshots go to
/// $KITE_SHOTS as phone-*.png. On a window that is wide from the start (the iPhone Duo's
/// inner display) only `testWideWindowGetsTheTabBar` runs; the rest need the bottom bar.
final class PhoneUITests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "iPhone only (iPad: PadUITests)")
        continueAfterFailure = false
        XCUIDevice.shared.appearance = .light
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
        XCUIDevice.shared.orientation = .portrait
    }

    // MARK: Helpers

    private func shot(_ name: String) {
        let path = ProcessInfo.processInfo.environment["KITE_SHOTS"] ?? "/tmp/kite-shots"
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: directory.appendingPathComponent("phone-\(name).png"))
    }

    /// A long page (so the bar can collapse), as a data: URL.
    static func page(_ title: String, color: String, cards: Int = 18) -> String {
        var body = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta name="theme-color" content="\(color)"><title>\(title)</title><style>
        body{font:17px -apple-system,system-ui;margin:0;color:#1c1c1d;background:#fafafb}
        header{background:\(color);color:#fff;padding:28px 22px 34px}
        header h1{margin:0;font-size:32px;letter-spacing:-.5px}
        header p{margin:8px 0 0;opacity:.85}
        main{padding:8px 18px}
        .c{background:#fff;border-radius:16px;padding:16px 18px;margin:14px 0;box-shadow:0 1px 3px rgba(0,0,0,.08)}
        .c h2{font-size:19px;margin:0 0 6px}.c p{margin:0;color:#555;line-height:1.4}
        @media(prefers-color-scheme:dark){body{background:#15161c;color:#eee}.c{background:#24262e}.c p{color:#aaa}}
        </style></head><body><header><h1>\(title)</h1><p>A local test page for Kite on iPhone.</p></header><main>
        """
        for index in 1...cards {
            body += "<div class=c><h2>Section \(index)</h2><p>Kite is a tiny, fast WebKit browser. This paragraph is here so the page scrolls and the address bar can collapse under the thumb.</p></div>"
        }
        body += "</main></body></html>"
        return "data:text/html;base64," + Data(body.utf8).base64EncodedString()
    }

    private func launch(urls: [String] = [], extra: [String] = [], needsBottomBar: Bool = true) throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-restoreTabs", "NO", "-KiteUIDemo", "YES", "-addressBarAtBottom", "YES"]
        if !urls.isEmpty { app.launchArguments += ["-KiteTestURLs", urls.joined(separator: " ")] }
        app.launchArguments += extra
        app.launch()
        if needsBottomBar {
            let window = app.windows.firstMatch.frame
            try XCTSkipIf(window.width > window.height && window.width >= 600, "a wide window gets the tab bar")
        }
        return app
    }

    private func pill(_ app: XCUIApplication) -> XCUIElement { app.buttons["addressPill"] }

    /// Waits for the test page titled `value`. A data: page has no host, so the pill says
    /// "Data URL" (never the page's own title); the page on screen is told by its heading.
    private func waitForPill(_ app: XCUIApplication, value: String, timeout: TimeInterval = 10) {
        let pillSays = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Data URL"), object: pill(app))
        let pageShows = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true"),
                                                  object: app.webViews.staticTexts[value].firstMatch)
        let result = XCTWaiter().wait(for: [pillSays, pageShows], timeout: timeout)
        if result != .completed {
            shot("failure-\(name)")
            let path = (ProcessInfo.processInfo.environment["KITE_SHOTS"] ?? "/tmp/kite-shots") + "/phone-failure-\(name).txt"
            try? app.debugDescription.write(toFile: path, atomically: true, encoding: .utf8)
        }
        XCTAssertEqual(result, .completed, "the page \(value) never showed under a pill saying Data URL")
    }

    // MARK: Tests

    func testStartPageLightAndDark() throws {
        let app = try launch()
        XCTAssertTrue(app.otherElements["startPage"].waitForExistence(timeout: 5))
        sleep(1)
        shot("start-light")
        app.terminate()
        XCUIDevice.shared.appearance = .dark
        sleep(1)
        let dark = try launch()
        XCTAssertTrue(dark.otherElements["startPage"].waitForExistence(timeout: 5))
        sleep(1)
        shot("start-dark")
    }

    func testBarCollapsesOnScroll() throws {
        let app = try launch(urls: [Self.page("Kite Test", color: "#434FCF")])
        waitForPill(app, value: "Kite Test")
        sleep(1)
        shot("page-expanded")
        XCTAssertTrue(app.buttons["back"].isHittable)
        app.webViews.firstMatch.swipeUp(velocity: .slow)
        sleep(1)
        shot("page-collapsed")
        XCTAssertFalse(app.buttons["back"].isHittable, "the bar should have collapsed")
        pill(app).tap()
        sleep(1)
        XCTAssertTrue(app.buttons["back"].isHittable, "tapping the small bar expands it")
    }

    func testEditingShowsSuggestions() throws {
        let app = try launch(urls: [Self.page("Kite Test", color: "#434FCF")])
        waitForPill(app, value: "Kite Test")
        pill(app).tap()
        let field = app.textFields["addressField"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        sleep(1)
        shot("editing-favorites")
        field.typeText("wi")
        sleep(1)
        shot("editing-suggestions")
        XCTAssertEqual(field.value as? String, "wikipedia.org", "the top hit completes inline")
        XCTAssertTrue(app.tables["suggestionsList"].cells.count > 1)
        app.buttons["cancelEditing"].tap()
        sleep(1)
        XCTAssertTrue(app.buttons["back"].isHittable)
    }

    func testTabOverview() throws {
        let app = try launch(urls: [Self.page("Kite Test", color: "#434FCF"), Self.page("Second Page", color: "#2E9E6B"),
                                Self.page("Third Page", color: "#E8833A")])
        waitForPill(app, value: "Third Page", timeout: 15)
        // Visit each tab (swiping the bar), so each leaves a snapshot behind.
        pill(app).swipeRight()
        waitForPill(app, value: "Second Page")
        pill(app).swipeRight()
        waitForPill(app, value: "Kite Test")
        sleep(1)
        pill(app).swipeLeft()
        waitForPill(app, value: "Second Page")
        pill(app).swipeLeft()
        waitForPill(app, value: "Third Page")
        sleep(1)
        app.buttons["tabs"].tap()
        XCTAssertTrue(app.otherElements["tabOverview"].waitForExistence(timeout: 3))
        sleep(1)
        shot("overview")
        XCTAssertEqual(app.cells.matching(identifier: "tabCard").count, 3)
        app.cells.matching(identifier: "tabCard").element(boundBy: 0).tap()
        waitForPill(app, value: "Kite Test")
    }

    func testPrivateBrowsing() throws {
        let app = try launch(urls: [Self.page("Kite Test", color: "#434FCF")])
        waitForPill(app, value: "Kite Test")
        app.buttons["tabs"].tap()
        XCTAssertTrue(app.otherElements["tabOverview"].waitForExistence(timeout: 3))
        app.segmentedControls["privateSwitch"].buttons.element(boundBy: 0).tap()
        sleep(1)
        shot("overview-private-empty")
        app.buttons["overviewNewTab"].tap()
        let field = app.textFields["addressField"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        sleep(1)
        app.buttons["cancelEditing"].tap()
        sleep(1)
        shot("private-start")
        pill(app).tap()
        field.typeText(Self.page("Private Page", color: "#7C5CDB", cards: 2) + "\n")
        waitForPill(app, value: "Private Page")
        sleep(1)
        shot("private-page")
    }

    func testTopAddressBarLayout() throws {
        let app = try launch(urls: [Self.page("Kite Test", color: "#434FCF")], extra: ["-addressBarAtBottom", "NO"])
        waitForPill(app, value: "Kite Test")
        sleep(1)
        shot("top-layout")
        XCTAssertTrue(app.buttons["toolbarTabs"].isHittable)
        app.webViews.firstMatch.swipeUp(velocity: .slow)
        sleep(1)
        shot("top-layout-collapsed")
    }

    func testSwipeBarSwitchesTabs() throws {
        let app = try launch(urls: [Self.page("Kite Test", color: "#434FCF"), Self.page("Second Page", color: "#2E9E6B")])
        waitForPill(app, value: "Second Page", timeout: 12)
        sleep(1)
        let bar = pill(app)
        bar.swipeRight()
        waitForPill(app, value: "Kite Test")
        bar.swipeLeft()
        waitForPill(app, value: "Second Page")
        // Past the last tab: a new tab.
        bar.swipeLeft()
        sleep(1)
        XCTAssertTrue(app.otherElements["startPage"].waitForExistence(timeout: 3))
    }

    /// The bar keeps its size (it must not grow from the inset it gives the page), also
    /// after a rotation there and back. The bottom row is the pill and the tabs button (on
    /// the iPhone Duo's outer display back sits above tabs, in the sensor column).
    private func assertBarGeometry(_ app: XCUIApplication, _ label: String) {
        let screen = app.windows.firstMatch.frame
        let back = app.buttons["back"].frame, tabs = app.buttons["tabs"].frame
        XCTAssertEqual(back.height, 48, accuracy: 1, "\(label): bar height (Safari's)")
        XCTAssertEqual(tabs.height, 48, accuracy: 1, "\(label): bar height (Safari's)")
        XCTAssertGreaterThan(tabs.maxY, screen.maxY - 40, "\(label): bar sits at the bottom")
        XCTAssertLessThan(tabs.maxY, screen.maxY - 4, "\(label): bar clears the screen edge")
        XCTAssertEqual(pill(app).frame.maxY, tabs.maxY, accuracy: 1, "\(label): pill and tabs on one row")
        XCTAssertLessThanOrEqual(back.maxY, tabs.maxY + 1, "\(label): back beside or above tabs")
    }

    /// Landscape gets Safari's landscape layout (toolbar and tab bar at the top); rotating
    /// back brings the same bottom bar, and the tabs are the same throughout.
    func testLandscape() throws {
        let app = try launch(urls: [Self.page("Kite Test", color: "#434FCF"), Self.page("Second Page", color: "#2E9E6B")])
        waitForPill(app, value: "Second Page", timeout: 12)
        sleep(1)
        assertBarGeometry(app, "portrait")
        let before = app.buttons["back"].frame
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        try XCTSkipIf(app.isDuo && !app.isWide, "the iPhone Duo's outer display stays upright: no landscape there")
        XCTAssertTrue(app.otherElements["padToolbar"].waitForExistence(timeout: 3))
        sleep(1)
        shot("landscape")
        XCTAssertTrue(app.buttons["tabsButton"].isHittable)
        XCTAssertEqual(app.collectionViews["tabBar"].cells.matching(identifier: "tab").count, 2)
        XCTAssertFalse(app.buttons["addressPill"].exists, "one chrome at a time")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(pill(app).waitForExistence(timeout: 3))
        waitForPill(app, value: "Second Page")
        sleep(1)
        XCTAssertEqual(app.buttons["back"].frame, before, "same bar after rotating back")
        assertBarGeometry(app, "portrait again")
    }

    /// Typing in the address field survives a rotation: the text moves to the other chrome.
    func testRotationKeepsWhatWasTyped() throws {
        let app = try launch(urls: [Self.page("Kite Test", color: "#434FCF")])
        waitForPill(app, value: "Kite Test")
        pill(app).tap()
        let field = app.textFields["addressField"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.typeText("kite brow")
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        try XCTSkipIf(app.isDuo && !app.isWide, "the iPhone Duo's outer display stays upright: no landscape there")
        XCTAssertTrue(app.otherElements["padToolbar"].waitForExistence(timeout: 3))
        sleep(1)
        shot("rotated-typing")
        let moved = app.textFields.firstMatch
        XCTAssertTrue(moved.waitForExistence(timeout: 2), "the field is still focused after rotating")
        XCTAssertTrue((moved.value as? String ?? "").hasPrefix("kite brow"), "typed text kept: \(String(describing: moved.value))")
        XCUIDevice.shared.orientation = .portrait
        sleep(2)
        XCTAssertTrue((app.textFields["addressField"].value as? String ?? "").hasPrefix("kite brow"))
    }

    /// A window on its side at least 600 pt wide (the iPhone Duo's inner display, which is
    /// 951 x 669 however it is held) shows the toolbar and tab bar, as Safari does there.
    func testWideWindowGetsTheTabBar() throws {
        let app = try launch(urls: [Self.page("Kite Test", color: "#434FCF"), Self.page("Second Page", color: "#2E9E6B")], needsBottomBar: false)
        let window = app.windows.firstMatch.frame
        try XCTSkipUnless(window.width > window.height && window.width >= 600, "needs a wide window (the Duo's inner display)")
        XCTAssertTrue(app.otherElements["padToolbar"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["addressPill"].exists)
        sleep(2)
        shot("wide-window")
        app.buttons["tabsButton"].tap()
        XCTAssertTrue(app.otherElements["tabOverview"].waitForExistence(timeout: 3))
        sleep(1)
        shot("wide-window-overview")
        let cards = app.cells.matching(identifier: "tabCard")
        XCTAssertEqual(cards.count, 2)
        XCTAssertEqual(cards.element(boundBy: 0).frame.minY, cards.element(boundBy: 1).frame.minY, accuracy: 1, "side by side")
    }

    func testPageMenuReachesSettingsAndLibrary() throws {
        let app = try launch(urls: [Self.page("Kite Test", color: "#434FCF")])
        waitForPill(app, value: "Kite Test")
        app.buttons["pageMenu"].tap()
        sleep(1)
        shot("page-menu")
        let settings = app.buttons["menu.settings"].exists ? app.buttons["menu.settings"] : app.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        settings.tap()
        XCTAssertTrue(app.tables["settingsTable"].waitForExistence(timeout: 3) || app.collectionViews["settingsTable"].waitForExistence(timeout: 1))
        shot("settings")
        let done = app.barButton("Done")
        XCTAssertTrue(done.waitForExistence(timeout: 3))
        done.tap()
        XCTAssertTrue(app.buttons["pageMenu"].waitForExistence(timeout: 3))
        app.buttons["pageMenu"].tap()
        let bookmarks = app.buttons["menu.library"]
        XCTAssertTrue(bookmarks.waitForExistence(timeout: 3))
        bookmarks.tap()
        XCTAssertTrue(app.tables["libraryTable"].waitForExistence(timeout: 3) || app.collectionViews["libraryTable"].waitForExistence(timeout: 1))
    }
}
