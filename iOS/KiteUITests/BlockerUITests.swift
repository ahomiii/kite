import XCTest

/// Settings ▸ Ad Blocker / Privacy as the settings screen shows them, and the screens
/// they open (light and dark), for design review.
final class BlockerUITests: XCTestCase {
    private func shot(_ name: String) {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: ScreenshotTests.shotsDirectory.appendingPathComponent("blocker-ui-\(name).png"))
    }

    func testSettingsSections() {
        for dark in [false, true] {
            let app = XCUIApplication()
            app.launchArguments += ["-restoreTabs", "NO", "-KiteUITestData", "YES", "-KiteOpenPanel", "settings",
                                    "-KiteAppearance", dark ? "dark" : "light"]
            app.launch()
            let toggle = app.staticTexts["Block Ads & Trackers"]
            // By name: on the iPad the hidden suggestions list is a table too.
            let table = app.tables["settingsTable"]
            XCTAssertTrue(table.waitForExistence(timeout: 10))
            for _ in 0..<8 where !toggle.isHittable { table.swipeUp() }
            XCTAssertTrue(toggle.waitForExistence(timeout: 5))
            sleep(1)
            shot("settings-\(dark ? "dark" : "light")")
            if !dark {
                app.staticTexts["Filter Lists"].tap()
                XCTAssertTrue(app.staticTexts["Update Now"].waitForExistence(timeout: 5))
                sleep(1)
                shot("filter-lists")
                app.backButton().tap()
                let report = app.staticTexts["Privacy Report"]
                for _ in 0..<4 where !report.isHittable { table.swipeUp() }
                report.tap()
                XCTAssertTrue(app.staticTexts["Most Blocked Trackers"].waitForExistence(timeout: 5))
                sleep(1)
                shot("privacy-report")
            }
            app.terminate()
        }
    }
}
