import XCTest

/// Round two's tab features through the UI, on whichever chrome the device gets: pin a tab
/// and make a tab group in the tab overview (then the iPad tab bar / the phone turned on its
/// side shows them), locked private browsing, the speaker on a tab playing audio.
/// Screenshots go to $KITE_SHOTS as tabs-<device>-*.png.
final class TabFeaturesUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.appearance = .light
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
        XCUIDevice.shared.orientation = .portrait
    }

    // MARK: Helpers

    private var device: String {
        if UIDevice.current.userInterfaceIdiom == .pad { return "pad" }
        let name = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? UIDevice.current.name
        guard name.contains("Duo") else { return "phone" }
        return XCUIApplication().windows.firstMatch.frame.width > 900 ? "duo-inner" : "duo-outer"
    }

    private func shot(_ name: String) {
        let path = ProcessInfo.processInfo.environment["KITE_SHOTS"] ?? "/tmp/kite-shots"
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: directory.appendingPathComponent("tabs-\(device)-\(name).png"))
    }

    static func page(_ title: String, color: String, audio: Bool = false) -> String {
        let play = audio ? """
        <button id=play style="font-size:28px;padding:24px 40px;margin:30px" onclick="window.c=new AudioContext();const o=c.createOscillator();const g=c.createGain();g.gain.value=0.02;o.connect(g);g.connect(c.destination);o.start();this.textContent='Playing'">Play</button>
        """ : ""
        let body = """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1"><title>\(title)</title>
        <style>body{font:17px -apple-system;margin:0;background:#fafafb}header{background:\(color);color:#fff;padding:40px 22px}
        @media(prefers-color-scheme:dark){body{background:#15161c;color:#eee}}</style></head>
        <body><header><h1>\(title)</h1></header>\(play)</body></html>
        """
        return "data:text/html;base64," + Data(body.utf8).base64EncodedString()
    }

    private func launch(_ urls: [String], extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-restoreTabs", "NO", "-KiteUIDemo", "YES", "-addressBarAtBottom", "YES",
                                "-KiteTestURLs", urls.joined(separator: " ")] + extra
        app.launch()
        return app
    }

    /// The tab overview, from either chrome.
    private func openOverview(_ app: XCUIApplication) {
        let phone = app.buttons["tabs"], pad = app.buttons["tabsButton"]
        if phone.waitForExistence(timeout: 5), phone.isHittable { phone.tap() } else { XCTAssertTrue(pad.waitForExistence(timeout: 3)); pad.tap() }
        XCTAssertTrue(app.otherElements["tabOverview"].waitForExistence(timeout: 4))
    }

    private func waitGone(_ element: XCUIElement, timeout: TimeInterval = 4) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    // MARK: Pinned tabs and tab groups

    func testPinTabAndMakeAGroup() throws {
        let app = launch([Self.page("Kite One", color: "#434FCF"), Self.page("Kite Two", color: "#2F8F8A"),
                          Self.page("Kite Three", color: "#C07A2C")])
        sleep(2)
        openOverview(app)
        let cards = app.cells.matching(identifier: "tabCard")
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 4))
        XCTAssertEqual(cards.count, 3)

        // Pin the first tab: it leaves the cards for the pinned row.
        cards.element(boundBy: 0).press(forDuration: 0.8)
        let pin = app.buttons["pinTab"]
        XCTAssertTrue(pin.waitForExistence(timeout: 3))
        pin.tap()
        let pinned = app.cells.matching(identifier: "pinnedTab")
        XCTAssertTrue(pinned.firstMatch.waitForExistence(timeout: 3))
        XCTAssertEqual(cards.count, 2)
        sleep(1)
        shot("overview-pinned")

        // Close All keeps the pinned tab: checked in the model; here, the group switcher.
        let switcher = app.buttons["groupSwitcher"]
        XCTAssertTrue(switcher.waitForExistence(timeout: 3))
        switcher.tap()
        let fromTabs = app.buttons["newGroupFromTabs"]
        XCTAssertTrue(fromTabs.waitForExistence(timeout: 3))
        sleep(1)
        shot("group-menu")
        fromTabs.tap()
        let field = app.textFields["groupNameField"]
        XCTAssertTrue(field.waitForExistence(timeout: 3))
        field.typeText("Work")
        app.alerts.buttons["Save"].tap()
        XCTAssertTrue(app.segmentedControls["privateSwitch"].buttons["Work"].waitForExistence(timeout: 3), "the switch names the group")
        XCTAssertEqual(cards.count, 3, "the group holds the three tabs (the pinned one unpinned)")
        sleep(1)
        shot("overview-group")

        // The ungrouped tabs are empty now; back to Work.
        switcher.tap()
        app.buttons["group-tabs"].tap()
        XCTAssertTrue(waitGone(cards.firstMatch))
        switcher.tap()
        app.buttons["group-Work"].tap()
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 3))

        // Pin again and leave: the chrome shows it.
        cards.element(boundBy: 1).press(forDuration: 0.8)
        app.buttons["pinTab"].tap()
        XCTAssertTrue(pinned.firstMatch.waitForExistence(timeout: 3))
        XCUIDevice.shared.appearance = .dark
        sleep(1)
        shot("overview-group-dark")
        XCUIDevice.shared.appearance = .light
        app.buttons["overviewDone"].tap()
        XCTAssertTrue(waitGone(app.otherElements["tabOverview"]))

        if UIDevice.current.userInterfaceIdiom == .phone, app.buttons["tabs"].exists {
            // On its side the phone gets the tab bar: the same tabs, the pinned one compact.
            XCUIDevice.shared.orientation = .landscapeLeft
            sleep(2)
            // The iPhone Duo's outer display stays upright: no tab bar there.
            if app.isDuo, !app.isWide { XCUIDevice.shared.orientation = .portrait; return }
            XCTAssertTrue(app.otherElements["padToolbar"].waitForExistence(timeout: 5) || app.buttons["tabsButton"].waitForExistence(timeout: 2))
            XCTAssertTrue(app.cells.matching(identifier: "pinnedTab").firstMatch.waitForExistence(timeout: 4))
            sleep(1)
            shot("landscape-tabbar")
            XCUIDevice.shared.orientation = .portrait
            XCTAssertTrue(app.buttons["tabs"].waitForExistence(timeout: 5))
            openOverview(app)
            XCTAssertTrue(app.segmentedControls["privateSwitch"].buttons["Work"].exists, "the group survived the chrome switch")
            XCTAssertEqual(app.cells.matching(identifier: "pinnedTab").count, 1)
            app.buttons["overviewDone"].tap()
        } else {
            XCTAssertTrue(app.cells.matching(identifier: "pinnedTab").firstMatch.waitForExistence(timeout: 4))
            shot("tabbar-pinned")
            app.buttons["sidebarButton"].tap()
            XCTAssertTrue(app.cells.staticTexts["Work"].waitForExistence(timeout: 3), "the sidebar lists the group")
            sleep(1)
            shot("sidebar-groups")
        }
    }

    // MARK: Locked private browsing

    func testPrivateBrowsingLocksInTheBackground() throws {
        let app = launch([Self.page("Kite One", color: "#434FCF")], extra: ["-KitePrivateLockAuth", "succeed"])
        sleep(2)
        openOverview(app)
        app.segmentedControls["privateSwitch"].buttons.element(boundBy: 0).tap()
        app.buttons["overviewNewTab"].tap()
        sleep(2)
        // Into the background and back: locked. Opening another app works on every device
        // (the Home button leaves the app in front on a simulator with two displays).
        XCUIDevice.shared.press(.home)
        sleep(1)
        if app.state == .runningForeground {
            let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
            settings.activate()
            // (Settings' first launch after a simulator boots can take a while.)
            _ = settings.wait(for: .runningForeground, timeout: 20)
        }
        // On the iPhone Duo XCUITest can go on reporting Kite as in front after another app took
        // the display; the lock cover below is what tells whether Kite's scene went to the background.
        _ = app.wait(for: .runningBackground, timeout: 10)
        sleep(1)
        app.activate()
        let unlock = app.buttons["unlockPrivate"]
        XCTAssertTrue(unlock.waitForExistence(timeout: 5), "private tabs lock")
        sleep(1)
        shot("private-locked")

        // Normal tabs stay usable.
        app.buttons["lockBackToTabs"].tap()
        XCTAssertTrue(waitGone(unlock))
        openOverview(app)
        app.segmentedControls["privateSwitch"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(unlock.waitForExistence(timeout: 3), "the private side of the overview stays covered")
        unlock.tap()
        XCTAssertTrue(waitGone(unlock), "unlocked")
        XCTAssertTrue(app.otherElements["tabOverview"].exists)
        sleep(1)
        shot("private-unlocked")
    }

    // MARK: Audio

    func testSpeakerOnATabPlayingAudio() throws {
        let app = launch([Self.page("Kite Audio", color: "#8A5BB5", audio: true)])
        let play = app.webViews.buttons["Play"]
        XCTAssertTrue(play.waitForExistence(timeout: 8))
        play.tap()
        sleep(2)
        openOverview(app)
        let speaker = app.buttons.matching(identifier: "tabAudio").firstMatch
        XCTAssertTrue(speaker.waitForExistence(timeout: 6), "WebKit reported the page playing (_isPlayingAudio)")
        XCTAssertEqual(speaker.label, "Mute Tab")
        shot("audio-playing")
        speaker.tap()
        XCTAssertTrue(app.buttons["Unmute Tab"].waitForExistence(timeout: 3))
        shot("audio-muted")
        app.cells.matching(identifier: "tabCard").firstMatch.press(forDuration: 0.8)
        XCTAssertTrue(app.buttons["unmuteTab"].waitForExistence(timeout: 3), "the tab menu offers Unmute Tab")
        app.buttons["unmuteTab"].tap()
        XCTAssertTrue(app.buttons["Mute Tab"].waitForExistence(timeout: 3))
    }
}
