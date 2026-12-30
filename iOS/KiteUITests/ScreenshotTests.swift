import XCTest

/// UI tests that drive the real app and save screenshots for design review.
/// Screenshots go to $KITE_SHOTS (default /tmp/kite-shots; the simulator shares the
/// Mac's file system), named <test>-<step>.png.
final class ScreenshotTests: XCTestCase {
    static var shotsDirectory: URL {
        let path = ProcessInfo.processInfo.environment["KITE_SHOTS"] ?? "/tmp/kite-shots"
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func shot(_ name: String) {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: Self.shotsDirectory.appendingPathComponent("\(name).png"))
    }

    func testLaunchAndLoad() {
        let app = XCUIApplication()
        app.launchArguments += ["-restoreTabs", "NO"]
        app.launch()
        shot("launch-start")
        // The idle address bar: iPhone's pill ("addressPill"; its text field only exists
        // for VoiceOver while editing), a visible field ("addressField"), or the iPad toolbar.
        let address = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier IN %@", ["addressPill", "addressField", "padToolbar"])).firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 5))
    }
}
