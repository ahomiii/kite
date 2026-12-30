import XCTest

/// The iPhone Duo's layouts: the page filling the inner display under the status column,
/// the save banner clear of the column on the outer display, the suggestions panel ending on
/// a whole row. Which tests run depends on the display the Duo is using when the run starts
/// (outer, folded: 466 x 678; inner, unfolded: 951 x 669), so run the suite once folded and
/// once unfolded. The suggestions test also runs on an iPhone turned on its side. Screenshots
/// go to $KITE_SHOTS as duo-*.png.
final class DuoUITests: XCTestCase {
    /// The Duo's status column (clock and indicators) at the top right of either display.
    private static let statusColumn: CGFloat = 84

    private var isDuo: Bool { ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.contains("Duo") == true }

    override func setUpWithError() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "iPhone and iPhone Duo only")
        continueAfterFailure = false
        XCUIDevice.shared.appearance = .light
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
        XCUIDevice.shared.orientation = .portrait
    }

    /// The app's own picture: `XCUIScreen.main` is the outer panel, dark while the Duo is open.
    private func shot(_ name: String, _ app: XCUIApplication) {
        let path = ProcessInfo.processInfo.environment["KITE_SHOTS"] ?? "/tmp/kite-shots"
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? app.screenshot().pngRepresentation.write(to: directory.appendingPathComponent("duo-\(name).png"))
    }

    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-restoreTabs", "NO"] + arguments
        app.launch()
        return app
    }

    private func isWide(_ window: CGRect) -> Bool { window.width > window.height && window.width >= 600 }

    /// A page with a full-width band at the top and enough text to scroll.
    private static var bandPage: String {
        let cards = (1...12).map { "<p>Section \($0). Kite is a tiny, fast WebKit browser.</p>" }.joined()
        let html = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1"><title>Band</title>
        <style>body{margin:0;font:17px -apple-system}#band{height:80px;background:#E8843A}p{margin:16px}</style></head>
        <body><div id="band" role="img" aria-label="Full width band"></div>\(cards)</body></html>
        """
        return "data:text/html;base64," + Data(html.utf8).base64EncodedString()
    }

    /// Inner display (the tab bar layout): the page reaches the window's right edge under the
    /// status column, as in Safari, while the toolbar's buttons stay clear of the column.
    func testInnerDisplayPageFillsTheWindow() throws {
        try XCTSkipUnless(isDuo, "iPhone Duo only")
        let app = launch(["-KiteTestURLs", Self.bandPage])
        let window = app.windows.firstMatch.frame
        try XCTSkipUnless(isWide(window), "needs the inner display (unfolded)")
        XCTAssertTrue(app.otherElements["padToolbar"].waitForExistence(timeout: 5))
        let band = app.webViews.images["Full width band"]
        XCTAssertTrue(band.waitForExistence(timeout: 10))
        sleep(1)
        shot("inner-page-fills", app)
        XCTAssertEqual(band.frame.minX, window.minX, accuracy: 1)
        XCTAssertEqual(band.frame.maxX, window.maxX, accuracy: 1, "the page stops short of the right edge")
        XCTAssertLessThanOrEqual(app.buttons["tabsButton"].frame.maxX, window.maxX - Self.statusColumn, "toolbar under the clock")
    }

    /// The save banner stays clear of the status column and the display's corners on the
    /// outer display, and under the bars on the inner one; it follows a fold.
    func testSaveBannerClearsTheStatusColumn() throws {
        try XCTSkipUnless(isDuo, "iPhone Duo only")
        let app = launch(["-KiteUITestData", "YES", "-KiteOpenPanel", "addressPrompt", "-KiteAppearance", "dark"])
        let banner = app.otherElements["saveAutofillBanner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        sleep(1)
        let window = app.windows.firstMatch.frame
        shot(isWide(window) ? "inner-banner" : "outer-banner", app)
        XCTAssertGreaterThanOrEqual(banner.frame.minX, window.minX + 8)
        if isWide(window) {
            XCTAssertGreaterThanOrEqual(banner.frame.minY, app.otherElements["padToolbar"].frame.maxY - 1, "banner over the toolbar")
        } else {
            XCTAssertLessThanOrEqual(banner.frame.maxX, window.maxX - Self.statusColumn, "banner under the clock")
            XCTAssertGreaterThanOrEqual(banner.frame.minY, window.minY + 12, "banner cut by the display's corner")
        }
        XCTAssertTrue(app.buttons["Not Now"].isHittable)
    }

    /// The tab bar layout's suggestions panel ends on a whole row (the rest scrolls), on the
    /// Duo's inner display and on an iPhone on its side.
    func testSuggestionsPanelEndsOnAWholeRow() throws {
        if !isDuo { XCUIDevice.shared.orientation = .landscapeLeft }
        let app = launch(["-KiteDemoData", "YES", "-KiteUIDemo", "YES", "-KiteDemoTabs", "2"])
        let window = app.windows.firstMatch.frame
        try XCTSkipUnless(isWide(window), "needs a wide window (the Duo unfolded, an iPhone on its side)")
        XCTAssertTrue(app.buttons["newTabButton"].waitForExistence(timeout: 10))
        sleep(1)
        app.typeKey("l", modifierFlags: .command)
        let table = app.tables["suggestions"]
        XCTAssertTrue(table.waitForExistence(timeout: 3))
        sleep(1)
        shot(isDuo ? "inner-suggestions" : "landscape-suggestions", app)
        let bottom = table.frame.maxY
        var cut = 0
        for cell in table.cells.allElementsBoundByIndex where cell.frame.minY < bottom - 1 && cell.frame.height > 0 {
            if cell.frame.maxY > bottom + 1 { cut += 1 }
        }
        XCTAssertEqual(cut, 0, "a row is cut at the panel's bottom edge")
        XCTAssertGreaterThan(table.cells.count, 0)
    }
}
