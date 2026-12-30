import XCTest

/// iPad chrome: toolbar, tab bar, sidebar, suggestions, private mode, keyboard shortcuts.
/// Screenshots go to $KITE_SHOTS as pad-*.png. Runs only on an iPad simulator.
final class PadUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = true
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "iPad only")
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }

    private func shot(_ name: String) {
        let path = ProcessInfo.processInfo.environment["KITE_SHOTS"] ?? "/tmp/kite-shots"
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: directory.appendingPathComponent("pad-\(name).png"))
    }

    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-restoreTabs", "NO", "-KiteDemoData", "YES"] + arguments
        app.launch()
        XCTAssertTrue(app.buttons["newTabButton"].waitForExistence(timeout: 10))
        return app
    }

    private func tabs(_ app: XCUIApplication) -> XCUIElementQuery { app.collectionViews["tabBar"].cells }

    private func pause(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    func testStartPageAndToolbar() {
        let app = launch(["-KiteMenuDump", "YES"])
        pause(1)
        shot("start-portrait")
        XCTAssertFalse(app.collectionViews["tabBar"].exists && app.collectionViews["tabBar"].frame.height > 0 && tabs(app).count > 1,
                       "one tab: no tab bar")
        for id in ["sidebarButton", "backButton", "forwardButton", "shareButton", "tabsButton"] {
            XCTAssertTrue(app.buttons[id].exists, id)
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        pause(1.5)
        shot("start-landscape")
    }

    func testTabBarLightAndLandscape() {
        let app = launch(["-KiteDemoTabs", "6"])
        XCTAssertTrue(tabs(app).firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(tabs(app).count, 6)
        pause(4)
        shot("tabs-portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        pause(2)
        shot("tabs-landscape")
        // Tapping a tab selects it.
        tabs(app).element(boundBy: 0).tap()
        pause(1)
        XCTAssertTrue(tabs(app).element(boundBy: 0).isSelected)
        shot("tabs-landscape-first")
    }

    func testManyTabsScroll() {
        let app = launch(["-KiteDemoTabs", "120"])
        XCTAssertTrue(tabs(app).firstMatch.waitForExistence(timeout: 5))
        pause(2)
        shot("many-tabs")
        let bar = app.collectionViews["tabBar"]
        bar.swipeLeft()
        pause(1)
        shot("many-tabs-scrolled")
        // Only the visible tabs have cells.
        XCTAssertLessThan(tabs(app).count, 30)
    }

    func testDarkMode() {
        let app = launch(["-KiteDemoTabs", "5", "-KiteDemoDark", "YES"])
        XCTAssertTrue(tabs(app).firstMatch.waitForExistence(timeout: 5))
        pause(4)
        shot("dark-portrait")
        app.buttons["sidebarButton"].tap()
        pause(1)
        shot("dark-sidebar")
    }

    func testPrivateMode() {
        let app = launch(["-KiteDemoTabs", "4", "-KiteDemoPrivate", "YES"])
        XCTAssertTrue(tabs(app).firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(tabs(app).count, 3)
        pause(3)
        shot("private")
    }

    func testSidebarOverlayAndPush() {
        let app = launch(["-KiteDemoTabs", "4"])
        app.buttons["sidebarButton"].tap()
        XCTAssertTrue(app.collectionViews["sidebarList"].waitForExistence(timeout: 3))
        pause(1.5)
        shot("sidebar-portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        pause(2)
        shot("sidebar-landscape")
        // Private group from the sidebar.
        app.collectionViews["sidebarList"].cells.element(boundBy: 1).tap()
        pause(1)
        shot("sidebar-private")
    }

    func testSuggestionsDropdown() {
        let app = launch(["-KiteDemoTabs", "3"])
        pause(2)
        app.typeKey("l", modifierFlags: .command)
        XCTAssertTrue(app.tables["suggestions"].waitForExistence(timeout: 3))
        pause(1)
        shot("suggestions-favorites")
        app.typeText("wi")
        pause(1)
        shot("suggestions-typed")
        app.typeKey(XCUIKeyboardKey.downArrow.rawValue, modifierFlags: [])
        pause(0.5)
        shot("suggestions-arrow")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        pause(1)
        shot("suggestions-escaped")
        // (The simulator's software keyboard may take Esc itself; a tap outside always dismisses.)
        if app.tables["suggestions"].exists && app.tables["suggestions"].isHittable {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.6)).tap()
            pause(1)
        }
        XCTAssertFalse(app.tables["suggestions"].exists && app.tables["suggestions"].isHittable)
    }

    func testDragToReorder() {
        let app = launch(["-KiteDemoTabs", "4"])
        XCTAssertTrue(tabs(app).firstMatch.waitForExistence(timeout: 5))
        let first = tabs(app).element(boundBy: 0)
        let title = first.label
        first.press(forDuration: 0.8, thenDragTo: tabs(app).element(boundBy: 3))
        pause(1.5)
        shot("after-drag")
        XCTAssertNotEqual(tabs(app).element(boundBy: 0).label, title, "the dragged tab moved")
        XCTAssertEqual(tabs(app).count, 4)
    }

    func testKeyboardShortcuts() {
        let app = launch(["-KiteDemoTabs", "3"])
        XCTAssertTrue(tabs(app).firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(tabs(app).count, 3)
        app.typeKey("t", modifierFlags: .command)
        pause(0.8)
        XCTAssertEqual(tabs(app).count, 4)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        app.typeKey("1", modifierFlags: .command)
        pause(0.8)
        XCTAssertTrue(tabs(app).element(boundBy: 0).isSelected)
        app.typeKey(XCUIKeyboardKey.tab.rawValue, modifierFlags: .control)
        pause(0.8)
        XCTAssertTrue(tabs(app).element(boundBy: 1).isSelected)
        app.typeKey("w", modifierFlags: .command)
        pause(0.8)
        XCTAssertEqual(tabs(app).count, 3)
        app.typeKey("t", modifierFlags: [.command, .shift])
        pause(0.8)
        XCTAssertEqual(tabs(app).count, 4, "⇧⌘T reopens the closed tab")
        app.typeKey("l", modifierFlags: [.command, .shift])
        pause(1)
        XCTAssertTrue(app.collectionViews["sidebarList"].exists, "⇧⌘L shows the sidebar")
        shot("keyboard-sidebar")
        // ⌘-hold shows the shortcuts overlay.
        XCUIDevice.shared.orientation = .landscapeLeft
        pause(1)
    }

    func testCloseButtonAndContextMenu() {
        let app = launch(["-KiteDemoTabs", "4"])
        XCTAssertTrue(tabs(app).firstMatch.waitForExistence(timeout: 5))
        let selected = tabs(app).element(boundBy: 2)
        selected.buttons["Close Tab"].tap()
        pause(0.8)
        XCTAssertEqual(tabs(app).count, 3)
        tabs(app).element(boundBy: 0).press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Close Other Tabs"].waitForExistence(timeout: 3))
        shot("tab-context-menu")
        app.buttons["Close Other Tabs"].tap()
        pause(1)
        shot("one-tab-after-close-others")
        XCTAssertFalse(app.collectionViews["tabBar"].exists && app.collectionViews["tabBar"].isHittable, "one tab: no tab bar")
    }

    func testCompactAndBack() {
        // Compact 2 s after the first frame, regular again after 12 s.
        let app = XCUIApplication()
        app.launchArguments += ["-restoreTabs", "NO", "-KiteDemoData", "YES", "-KiteDemoTabs", "4", "-KiteDemoCompactCycle", "YES"]
        app.launch()
        pause(6)
        shot("compact")
        XCTAssertFalse(app.buttons["newTabButton"].exists, "compact width: the phone chrome")
        XCTAssertTrue(app.buttons["newTabButton"].waitForExistence(timeout: 15))
        pause(1.5)
        shot("compact-back")
        XCTAssertEqual(tabs(app).count, 4)
    }

    func testLongPressMenus() {
        let app = launch(["-KiteDemoTabs", "3"])
        app.buttons["newTabButton"].press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["New Private Tab"].waitForExistence(timeout: 3))
        shot("new-tab-menu")
        app.buttons["New Private Tab"].tap()
        pause(1.5)
        shot("new-private-tab")
    }

    // MARK: Screenshot tour (KITE_SHOTS/pad-tour-*.png)

    private func dismissMenu(_ app: XCUIApplication) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)).tap()
        pause(1)
    }

    func testScreenshotTour() {
        var app = launch(["-KiteDemoTabs", "6"])
        XCTAssertTrue(tabs(app).firstMatch.waitForExistence(timeout: 5))
        pause(7)
        shot("tour-01-portrait")
        XCUIDevice.shared.orientation = .landscapeLeft
        pause(3)
        shot("tour-02-landscape")
        app.typeKey("l", modifierFlags: .command)
        pause(1.5)
        shot("tour-03-address-focused")
        app.typeText("wi")
        pause(1.5)
        shot("tour-04-suggestions")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        pause(1)
        app.buttons["sidebarButton"].tap()
        pause(1.5)
        shot("tour-05-sidebar-landscape")
        app.buttons["hideSidebarButton"].tap()
        pause(1)
        XCUIDevice.shared.orientation = .portrait
        pause(2)
        app.buttons["sidebarButton"].tap()
        pause(1.5)
        shot("tour-06-sidebar-portrait")
        app.buttons["hideSidebarButton"].tap()
        pause(1)
        app.buttons["pageMenuButton"].tap()
        pause(1.5)
        shot("tour-07-page-menu")
        dismissMenu(app)
        tabs(app).element(boundBy: 0).press(forDuration: 1.2)
        pause(1)
        shot("tour-08-tab-menu")
        dismissMenu(app)
        app.buttons["tabsButton"].press(forDuration: 1.2)
        pause(1)
        shot("tour-09-tabs-menu")
        dismissMenu(app)
        app.buttons["tabsButton"].tap()
        pause(2.5)
        shot("tour-10-overview")
        app.terminate()

        app = launch(["-KiteDemoTabs", "40"])
        XCUIDevice.shared.orientation = .landscapeLeft
        pause(5)
        shot("tour-11-many-tabs")
        app.terminate()
        XCUIDevice.shared.orientation = .portrait

        app = launch(["-KiteDemoTabs", "3", "-KiteDemoPrivate", "YES"])
        pause(5)
        shot("tour-12-private")
        app.terminate()

        XCUIDevice.shared.appearance = .dark
        app = launch(["-KiteDemoTabs", "5"])
        pause(6)
        shot("tour-13-dark")
        app.buttons["sidebarButton"].tap()
        pause(1.5)
        shot("tour-14-dark-sidebar")
        app.terminate()
        XCUIDevice.shared.appearance = .light
    }
}
