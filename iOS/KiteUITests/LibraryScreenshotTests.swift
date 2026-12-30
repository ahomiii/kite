import XCTest

/// Library, settings and passwords screenshots (light and dark) for design review.
/// The app opens each screen itself (debug hooks: -KiteUITestData seeds sample data in
/// a temporary folder, -KiteOpenPanel opens the screen), so these don't depend on the
/// browser chrome's buttons.
final class LibraryScreenshotTests: XCTestCase {
    private func shot(_ name: String) {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: ScreenshotTests.shotsDirectory.appendingPathComponent("\(name).png"))
    }

    private var device: String { UIDevice.current.userInterfaceIdiom == .pad ? "pad" : "phone" }

    @discardableResult
    private func launch(_ panel: String, dark: Bool = false, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-restoreTabs", "NO", "-KiteUITestData", "YES", "-KiteOpenPanel", panel,
                                "-KiteAppearance", dark ? "dark" : "light"] + extra
        app.launch()
        return app
    }

    /// The sheet at its full height: dragged up by its grabber (a swipe in the middle of a
    /// short screen, like the iPhone Duo's outer display, lands in the list and scrolls it).
    private func expandSheet(_ app: XCUIApplication) {
        if app.sheetGrabber.exists { app.sheetGrabber.swipeUp() } else { app.swipeUp() }
    }

    private func capture(_ name: String, dark: Bool) {
        shot("\(device)-\(name)-\(dark ? "dark" : "light")")
    }

    func testLibraryBookmarks() {
        for dark in [false, true] {
            let app = launch("library", dark: dark)
            let table = app.tables["libraryTable"]
            XCTAssertTrue(table.waitForExistence(timeout: 10))
            XCTAssertTrue(table.staticTexts["Favorites"].waitForExistence(timeout: 5))
            XCTAssertTrue(table.staticTexts["Work"].exists)
            sleep(2)   // icons
            capture("library-bookmarks", dark: dark)
            if !dark {
                // Expanded sheet, then into a folder.
                expandSheet(app)
                sleep(1)
                capture("library-bookmarks-large", dark: dark)
                table.staticTexts["Work"].tap()
                XCTAssertTrue(app.staticTexts["Blog | WebKit"].waitForExistence(timeout: 5))
                sleep(1)
                capture("library-folder", dark: dark)
            }
            app.terminate()
        }
    }

    func testLibraryEditMode() {
        let app = launch("library")
        XCTAssertTrue(app.tables["libraryTable"].waitForExistence(timeout: 10))
        expandSheet(app)
        app.buttons["Edit"].firstMatch.tap()
        sleep(1)
        capture("library-edit", dark: false)
        // Context menu on a bookmark.
        app.toolbars.buttons["Done"].tap()
        let row = app.tables["libraryTable"].staticTexts["BBC News"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Open in New Private Tab"].waitForExistence(timeout: 5))
        capture("library-context-menu", dark: false)
    }

    func testReadingListAndHistory() {
        for dark in [false, true] {
            var app = launch("readingList", dark: dark)
            XCTAssertTrue(app.tables["libraryTable"].staticTexts["Designing for Liquid Glass on the Web"].waitForExistence(timeout: 10))
            sleep(2)
            capture("library-reading-list", dark: dark)
            app.terminate()

            app = launch("history", dark: dark)
            XCTAssertTrue(app.tables["libraryTable"].staticTexts["Kite - Wikipedia"].waitForExistence(timeout: 10))
            expandSheet(app)
            sleep(2)
            capture("library-history", dark: dark)
            app.terminate()
        }
    }

    func testHistorySwipeDelete() {
        let app = launch("history")
        let table = app.tables["libraryTable"]
        let row = table.staticTexts["Hacker News"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        // A short screen (the iPhone Duo's outer display) shows fewer rows: scroll to it.
        expandSheet(app)
        for _ in 0..<4 where !row.isHittable { table.swipeUp(velocity: .slow) }
        row.swipeLeft()
        let delete = table.buttons["Delete"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        capture("library-history-swipe", dark: false)
        delete.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
    }

    func testClearHistorySheet() {
        let app = launch("clearHistory")
        XCTAssertTrue(app.tables["clearHistoryTable"].waitForExistence(timeout: 10))
        sleep(1)
        capture("clear-history", dark: false)
        app.tables["clearHistoryTable"].staticTexts["All Time"].tap()
        app.tables["clearHistoryTable"].cells["confirmClearHistory"].tap()
        // The history list is empty afterwards.
        XCTAssertTrue(app.staticTexts["No History"].waitForExistence(timeout: 10))
        capture("library-history-empty", dark: false)
    }

    func testSettings() {
        for dark in [false, true] {
            let app = launch("settings", dark: dark)
            let table = app.tables["settingsTable"]
            XCTAssertTrue(table.waitForExistence(timeout: 10))
            XCTAssertTrue(table.staticTexts["Search Engine"].exists)
            sleep(1)
            capture("settings-top", dark: dark)
            table.swipeUp()
            sleep(1)
            capture("settings-middle", dark: dark)
            table.swipeUp()
            table.swipeUp()
            sleep(1)
            capture("settings-bottom", dark: dark)
            if !dark {
                table.cells["About Kite"].tap()
                XCTAssertTrue(app.staticTexts["Share Anonymous Telemetry"].waitForExistence(timeout: 5))
                sleep(1)
                capture("settings-about", dark: dark)
            }
            app.terminate()
        }
    }

    func testSearchEngineChoice() {
        let app = launch("settings")
        let table = app.tables["settingsTable"]
        XCTAssertTrue(table.waitForExistence(timeout: 10))
        table.staticTexts["Search Engine"].tap()
        XCTAssertTrue(app.staticTexts["DuckDuckGo"].waitForExistence(timeout: 5))
        app.staticTexts["DuckDuckGo"].tap()
        capture("settings-search-engine", dark: false)
        app.backButton().tap()
        XCTAssertTrue(table.staticTexts["DuckDuckGo"].waitForExistence(timeout: 5))
    }

    func testPasswords() {
        for dark in [false, true] {
            let app = launch("passwords", dark: dark)
            let table = app.tables["passwordsTable"]
            XCTAssertTrue(table.waitForExistence(timeout: 10))
            XCTAssertTrue(table.staticTexts["github.com"].waitForExistence(timeout: 5))
            sleep(1)
            capture("passwords", dark: dark)
            if !dark {
                table.staticTexts["github.com"].tap()
                XCTAssertTrue(app.tables["passwordDetail"].waitForExistence(timeout: 5))
                app.tables["passwordDetail"].staticTexts["Password"].tap()
                XCTAssertTrue(app.staticTexts["fixture-1"].waitForExistence(timeout: 5))
                sleep(1)
                capture("password-detail", dark: dark)
            }
            app.terminate()
        }
    }

    func testSavePasswordBanner() {
        for dark in [false, true] {
            let app = launch("savePrompt", dark: dark)
            XCTAssertTrue(app.otherElements["savePasswordBanner"].waitForExistence(timeout: 10) || app.buttons["Save"].waitForExistence(timeout: 5))
            sleep(1)
            capture("save-password", dark: dark)
            app.terminate()
        }
    }
}
