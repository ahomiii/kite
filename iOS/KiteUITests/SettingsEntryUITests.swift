import XCTest

/// Settings is one menu away wherever the user is: the page menu (next to its button on iPhone, the
/// last row of the toolbar field's menu on iPad and an unfolded iPhone Duo) and the tab
/// overview's "…" menu. Runs on any device; each path the device has is reached and closed.
/// Screenshots go to $KITE_SHOTS as settings-entry-*.png.
final class SettingsEntryUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        // Only when needed: setting it waits for SpringBoard to settle, minutes on an iPad.
        if XCUIDevice.shared.appearance != .light { XCUIDevice.shared.appearance = .light }
        super.tearDown()
    }

    private func shot(_ name: String) {
        let path = ProcessInfo.processInfo.environment["KITE_SHOTS"] ?? "/tmp/kite-shots"
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let size = XCUIApplication().windows.firstMatch.frame.size
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: directory.appendingPathComponent("settings-entry-\(Int(size.width))x\(Int(size.height))-\(name).png"))
    }

    private func launch(dark: Bool = false, largeText: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        if largeText { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"] }
        let appearance: XCUIDevice.Appearance = dark ? .dark : .light
        if XCUIDevice.shared.appearance != appearance { XCUIDevice.shared.appearance = appearance }
        app.launchArguments += ["-restoreTabs", "NO", "-KiteUIDemo", "YES", "-addressBarAtBottom", "YES",
                                "-KiteTestURLs", PhoneUITests.page("Kite Test", color: "#434FCF")]
        app.launch()
        return app
    }

    /// The page menu's button: the pill's (iPhone) or the toolbar field's (iPad layout).
    private func pageMenu(_ app: XCUIApplication) -> XCUIElement {
        let phone = app.buttons["pageMenu"], pad = app.buttons["pageMenuButton"]
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if pad.exists && pad.isHittable { return pad }
            if phone.exists && phone.isHittable { return phone }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTFail("no page menu button")
        return phone
    }

    private func settingsOpened(_ app: XCUIApplication) -> Bool {
        app.tables["settingsTable"].waitForExistence(timeout: 5)
    }

    private func closeSettings(_ app: XCUIApplication) {
        let done = app.barButton("Done")
        XCTAssertTrue(done.waitForExistence(timeout: 3))
        done.tap()
        XCTAssertTrue(app.tables["settingsTable"].waitForNonExistence(timeout: 5))
    }

    func testPageMenuHasSettingsOnScreen() {
        for (name, dark, largeText) in [("light", false, false), ("dark", true, false), ("large-text", false, true)] {
            let app = launch(dark: dark, largeText: largeText)
            sleep(2)
            pageMenu(app).tap()
            let settings = app.buttons["menu.settings"]
            XCTAssertTrue(settings.waitForExistence(timeout: 3), "Settings is in the page menu (\(name))")
            // On screen without scrolling the menu.
            XCTAssertTrue(settings.isHittable, "Settings is on screen when the menu opens (\(name))")
            sleep(1)
            shot("page-menu-\(name)")
            settings.tap()
            XCTAssertTrue(settingsOpened(app))
            sleep(1)
            shot("settings-\(name)")
            closeSettings(app)
            app.terminate()
        }
    }

    func testTabOverviewMenuEndsWithSettings() {
        let app = launch()
        sleep(2)
        let tabs = app.buttons["tabs"].exists ? app.buttons["tabs"] : app.buttons["tabsButton"]
        XCTAssertTrue(tabs.waitForExistence(timeout: 10))
        tabs.tap()
        XCTAssertTrue(app.otherElements["tabOverview"].waitForExistence(timeout: 5))
        let more = app.buttons["overviewMore"]
        XCTAssertTrue(more.waitForExistence(timeout: 3))
        more.tap()
        let settings = app.buttons["overviewSettings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3), "Settings is in the overview's menu")
        sleep(1)
        shot("overview-menu")
        settings.tap()
        XCTAssertTrue(settingsOpened(app))
        closeSettings(app)
        XCTAssertTrue(app.otherElements["tabOverview"].exists, "back on the overview")
    }
}
