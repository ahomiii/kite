import XCTest

/// Navigation bar buttons wherever UIKit puts them. On the iPhone Duo's outer display a
/// sheet's bar buttons (back, Done, Search) move into the sensor column beside it, in a
/// toolbar of their own, outside the navigation bar.
extension XCUIApplication {
    /// The back button of the page on top (waits up to `timeout` for either place).
    func backButton(timeout: TimeInterval = 5) -> XCUIElement {
        first(of: [buttons.matching(identifier: "BackButton").firstMatch, navigationBars.buttons.element(boundBy: 0)], timeout: timeout)
    }

    /// A bar button by its label ("Done", "Edit"), waiting up to `timeout` for either place.
    func barButton(_ label: String, timeout: TimeInterval = 5) -> XCUIElement {
        first(of: [navigationBars.buttons[label], toolbars["Toolbar"].buttons[label]], timeout: timeout)
    }

    private func first(of candidates: [XCUIElement], timeout: TimeInterval) -> XCUIElement {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let found = candidates.first(where: \.exists) { return found }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return candidates[0]
    }

    /// The sheet's grabber, when the sheet has more than one size.
    var sheetGrabber: XCUIElement { buttons["Sheet Grabber"] }

    /// Whether the window is the iPhone Duo's (by the simulator's name; the display in use
    /// comes from the window's size).
    var isDuo: Bool { ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.contains("Duo") == true }

    /// The window is wide (on its side and at least 600 pt): the tab bar layout.
    var isWide: Bool {
        let window = windows.firstMatch.frame
        return window.width > window.height && window.width >= 600
    }
}

extension XCUIElement {
    /// On screen inside `container`, by frame, clear of its top `margin` (the navigation bar).
    /// On the iPhone Duo's outer display the sensor column's toolbar is an element lying over
    /// the whole sheet, so `isHittable` is false for every row under it.
    func isShown(in container: XCUIElement, margin: CGFloat = 100) -> Bool {
        guard exists else { return false }
        let row = frame, box = container.frame
        return !row.isEmpty && row.minY >= box.minY + margin && row.maxY <= box.maxY - 8
    }
}
