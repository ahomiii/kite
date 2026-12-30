import XCTest

/// The start page on any device: layout in light, dark, landscape and private (screenshots
/// to $KITE_SHOTS as start-<device>-<name>.png), the long-press menu, removing and
/// reordering tiles, opening a site.
final class StartPageUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
    }

    private func launch(demo: Bool = true, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-restoreTabs", "NO", "-KiteUITestData", "YES"]
        if demo { app.launchArguments += ["-KiteUIDemo", "YES"] }
        app.launchArguments += extra
        app.launch()
        XCTAssertTrue(app.otherElements["startPage"].waitForExistence(timeout: 10))
        return app
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["KITE_SHOTS"] ?? "/tmp/kite-shots", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let size = app.windows.firstMatch.frame.size
        let device = "\(UIDevice.current.userInterfaceIdiom == .pad ? "pad" : "phone")-\(Int(size.width))x\(Int(size.height))"
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: directory.appendingPathComponent("start-\(device)-\(name).png"))
    }

    /// Waits for `element`; on failure the app's tree goes next to the screenshots.
    private func require(_ element: XCUIElement, in app: XCUIApplication, timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line) {
        guard !element.waitForExistence(timeout: timeout) else { return }
        let path = (ProcessInfo.processInfo.environment["KITE_SHOTS"] ?? "/tmp/kite-shots") + "/failure-\(name).txt"
        try? app.debugDescription.write(toFile: path, atomically: true, encoding: .utf8)
        XCTFail("missing \(element)", file: file, line: line)
    }

    /// Lets favicons and the picture arrive before a screenshot.
    private func settle(_ seconds: UInt32 = 3) { sleep(seconds) }

    func testLayoutLightDarkLandscape() {
        let app = launch(extra: ["-KiteAppearance", "light"])
        XCTAssertTrue(app.staticTexts["Favorites"].exists)
        XCTAssertTrue(app.staticTexts["Frequently Visited"].exists)
        XCTAssertFalse(app.buttons["privacyReport"].exists, "no privacy report on the start page")
        settle()
        shot(app, "light")
        XCUIDevice.shared.orientation = .landscapeLeft
        settle(2)
        shot(app, "landscape")
        // Titles line up with the squares after the grid re-flows (4 to 8 columns on a phone).
        let title = app.staticTexts["Favorites"].frame, tile = app.links.firstMatch.frame
        XCTAssertGreaterThanOrEqual(title.minX, tile.minX, "title not left of the grid")
        XCTAssertLessThan(title.minX, tile.minX + tile.width / 2, "title starts at the first square")
        XCUIDevice.shared.orientation = .portrait
        app.terminate()

        let dark = launch(extra: ["-KiteAppearance", "dark"])
        settle()
        shot(dark, "dark")
    }

    func testPrivatePage() {
        let app = launch(extra: ["-KiteStartPagePrivate", "YES"])
        XCTAssertTrue(app.otherElements["privateStartPage"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Private Browsing"].exists)
        XCTAssertFalse(app.links["Apple"].isHittable, "no favorites in a private tab")
        settle(2)
        shot(app, "private")
    }

    func testMenuDeleteAndRemove() {
        let app = launch(demo: false)
        let github = app.links["GitHub"]
        require(github, in: app)
        settle(2)
        github.press(forDuration: 1.2)
        for title in ["Open", "Open in New Tab", "Open in Private Tab", "Copy", "Share…", "Edit…", "Delete"] {
            XCTAssertTrue(app.buttons[title].waitForExistence(timeout: 5), title)
        }
        settle(2)
        shot(app, "menu")
        app.buttons["Delete"].tap()
        XCTAssertTrue(github.waitForNonExistence(timeout: 5), "deleted favorite leaves")

        // A frequently visited site: Remove hides it.
        let header = app.staticTexts["Frequently Visited"]
        guard header.waitForExistence(timeout: 3) else { return }
        let frequent = app.links.allElementsBoundByIndex.filter { $0.frame.minY > header.frame.maxY }
        guard let first = frequent.first else { return }
        let label = first.label
        first.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Remove"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Edit…"].exists)
        app.buttons["Remove"].tap()
        XCTAssertTrue(app.links[label].waitForNonExistence(timeout: 5), "\(label) removed")
    }

    func testReorderFavorites() {
        let app = launch(demo: false)
        let apple = app.links["Apple"], wikipedia = app.links["Wikipedia"], news = app.links["Hacker News"]
        require(apple, in: app)
        XCTAssertLessThan(apple.frame.minX, wikipedia.frame.minX)
        apple.press(forDuration: 0.9, thenDragTo: news)
        sleep(2)
        XCTAssertGreaterThan(app.links["Apple"].frame.minX, app.links["Wikipedia"].frame.minX, "Apple moved after Wikipedia")
    }

    func testTapOpensSite() {
        let app = launch()
        let tile = app.links["Wikipedia"]
        require(tile, in: app)
        tile.tap()
        // The start page stays until the page paints (at most 4 s), then fades away.
        XCTAssertTrue(app.otherElements["startPage"].waitForNonExistence(timeout: 15))
    }
}
