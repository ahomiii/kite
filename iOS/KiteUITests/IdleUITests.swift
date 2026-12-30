import XCTest

/// Holds the app still in a state for `KITE_IDLE_HOLD` seconds (default 20) while a script
/// outside samples the process (docs/ios-performance.md, round 3, "Idle"): the start page at
/// rest, a start page tile's long-press menu open, a page's link menu open. Each state writes
/// `<name>` to `KITE_IDLE_MARK` (a file) when it begins, `-` when it ends. Not part of the
/// regular UI test runs' expectations: it only holds.
final class IdleUITests: XCTestCase {
    private var hold: TimeInterval { Double(ProcessInfo.processInfo.environment["KITE_IDLE_HOLD"] ?? "") ?? 20 }

    private func mark(_ name: String) {
        guard let path = ProcessInfo.processInfo.environment["KITE_IDLE_MARK"] else { return }
        try? name.write(toFile: path, atomically: true, encoding: .utf8)
    }

    func testHoldStartPageAndTileMenu() {
        let app = XCUIApplication()
        app.launchArguments += ["-restoreTabs", "NO", "-KiteUITestData", "YES"]
        app.launch()
        let github = app.links["GitHub"]
        XCTAssertTrue(github.waitForExistence(timeout: 15))
        sleep(3)
        mark("startPage")
        sleep(UInt32(hold))
        mark("-")
        github.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Open in New Tab"].waitForExistence(timeout: 8))
        sleep(2)
        mark("tileMenu")
        sleep(UInt32(hold))
        mark("-")
    }

    func testHoldLinkMenu() {
        let app = XCUIApplication()
        app.launchArguments += ["-restoreTabs", "NO", "-KiteScenario", "article"]
        app.launch()
        let link = app.webViews.links["News"]
        XCTAssertTrue(link.waitForExistence(timeout: 15))
        sleep(3)
        mark("page")
        sleep(UInt32(hold))
        mark("-")
        link.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Open in New Tab"].waitForExistence(timeout: 8))
        sleep(2)
        mark("linkMenu")
        sleep(UInt32(hold))
        mark("-")
    }
}
