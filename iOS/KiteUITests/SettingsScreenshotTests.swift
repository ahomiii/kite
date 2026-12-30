import XCTest

/// Settings screenshots for design review (KITE_SHOTS), on whatever device and window size
/// the run uses (iPhone, iPad, either display of an iPhone Duo). The app opens Settings itself
/// (-KiteOpenPanel); -KiteSyncPreview shows the iCloud Sync page in a given state without iCloud.
final class SettingsScreenshotTests: XCTestCase {
    private var prefix: String {
        let size = XCUIApplication().windows.firstMatch.frame.size
        return "\(UIDevice.current.userInterfaceIdiom == .pad ? "pad" : "phone")-\(Int(size.width))x\(Int(size.height))"
    }

    private func shot(_ name: String) {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: ScreenshotTests.shotsDirectory.appendingPathComponent("settings-\(prefix)-\(name).png"))
    }

    @discardableResult
    private func launch(_ panel: String = "settings", dark: Bool = false, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-restoreTabs", "NO", "-KiteUITestData", "YES", "-KiteOpenPanel", panel,
                                "-KiteAppearance", dark ? "dark" : "light"] + extra
        app.launch()
        return app
    }

    /// Scrolls the list until `text` is fully on screen.
    private func reveal(_ text: String, in table: XCUIElement) -> XCUIElement {
        let element = table.staticTexts[text]
        for _ in 0..<10 where !(element.exists && (element.isHittable || element.isShown(in: table))) { table.swipeUp() }
        return element
    }

    func testMainList() {
        let app = launch()
        let table = app.tables["settingsTable"]
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        sleep(1)
        shot("top")

        // Performance: both choices; choosing one moves the checkmark.
        XCTAssertTrue(reveal("Forget What Kite Learned", in: table).exists)
        sleep(1)
        shot("performance")
        // Choosing the mode that isn't chosen moves the checkmark (and back, for the next run).
        let efficiency = table.cells.containing(.staticText, identifier: "Efficiency").element(boundBy: 0)
        let performanceRow = table.cells.containing(.staticText, identifier: "Performance").element(boundBy: 0)
        let other = efficiency.isSelected ? performanceRow : efficiency
        // A short screen (the iPhone Duo's outer display) can't show both rows with the footer.
        // (isHittable is true for a row half under the sheet's top edge; a tap there misses it.)
        for _ in 0..<4 where !other.isShown(in: table, margin: 40) { table.swipeDown(velocity: .slow) }
        other.tap()
        sleep(1)
        XCTAssertTrue(other.isSelected, "the chosen mode is marked")
        shot("performance-chosen")
        efficiency.tap()

        // A long choice: a pushed list with a checkmark.
        reveal("Sleep Inactive Tabs", in: table).tap()
        XCTAssertTrue(app.staticTexts["After 6 Hours"].waitForExistence(timeout: 5))
        sleep(1)
        shot("sleep-picker")

        // Resizing the window (rotation) with a pushed page keeps the page.
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        XCTAssertTrue(app.staticTexts["After 6 Hours"].exists, "the pushed page survives a resize")
        shot("sleep-picker-landscape")
        XCUIDevice.shared.orientation = .portrait
        sleep(2)
        app.terminate()

        let again = launch()
        let list = again.tables["settingsTable"]
        XCTAssertTrue(list.waitForExistence(timeout: 10))
        for _ in 0..<12 { list.swipeUp() }
        sleep(1)
        shot("bottom")

        // Search (on the iPhone Duo's outer display a Search button in the sensor column opens the field).
        let field = again.searchFields.firstMatch
        if !field.waitForExistence(timeout: 3) {
            let search = again.toolbars["Toolbar"].buttons["Search"]
            if search.exists { search.tap() }
        }
        XCTAssertTrue(field.waitForExistence(timeout: 3), "Settings can be searched")
        field.tap()
        field.typeText("sync")
        sleep(1)
        shot("search")
        XCTAssertTrue(list.staticTexts["iCloud Sync"].waitForExistence(timeout: 3), "search finds iCloud Sync")
    }

    func testDark() {
        let app = launch(dark: true)
        XCTAssertTrue(app.tables["settingsTable"].waitForExistence(timeout: 10))
        sleep(1)
        shot("top-dark")
    }

    func testAbout() {
        let app = launch("about")
        XCTAssertTrue(app.staticTexts["Share Anonymous Telemetry"].waitForExistence(timeout: 10))
        sleep(1)
        shot("about")
        // The About page's own list (other tables, like the hidden address bar suggestions, may exist).
        let table = app.tables.containing(.staticText, identifier: "Share Anonymous Telemetry").element(boundBy: 0)
        reveal("Terms of Use and Privacy Notice", in: table).tap()
        let terms = app.webViews["termsWebView"]
        XCTAssertTrue(terms.waitForExistence(timeout: 10))
        // The bundled notice renders (a first web content process can take a few seconds).
        XCTAssertTrue(terms.staticTexts["Kite Terms of Use"].waitForExistence(timeout: 20), "the notice shows")
        sleep(1)
        shot("terms")
    }

    func testClearHistory() {
        let app = launch("clearHistory")
        XCTAssertTrue(app.tables["clearHistoryTable"].waitForExistence(timeout: 10))
        sleep(1)
        shot("clear-history")
    }

    func testSyncStates() {
        for state in ["synced", "rejected", "noAccount", "notSetUp", "syncing", "error", "removed", "off", "unsupported"] {
            let app = launch(extra: ["-KiteSyncPreview", state])
            let table = app.tables["settingsTable"]
            XCTAssertTrue(table.waitForExistence(timeout: 10))
            reveal("iCloud Sync", in: table).tap()
            XCTAssertTrue(app.staticTexts["Sync Logins with iCloud"].waitForExistence(timeout: 5), state)
            sleep(1)
            shot("sync-\(state)")
            if state == "rejected" {
                app.staticTexts["Asked to Sign In Again"].tap()
                XCTAssertTrue(app.staticTexts["google.com"].waitForExistence(timeout: 5))
                sleep(1)
                shot("sync-rejected-list")
            }
            app.terminate()
        }
    }
}
