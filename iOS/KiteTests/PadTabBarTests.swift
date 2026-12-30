import XCTest
@testable import Kite

/// The iPad tab bar's width math and the zoom steps.
final class PadTabBarTests: XCTestCase {
    let metrics = TabBarMetrics(minWidth: 112, selectedMinWidth: 196)

    func testFewTabsShareTheBarEqually() {
        let widths = metrics.widths(count: 2, available: 800)
        XCTAssertEqual(widths.normal, 400)
        XCTAssertEqual(widths.selected, 400)
        XCTAssertEqual(widths.content, 800)
        XCTAssertEqual(metrics.widths(count: 4, available: 800).normal, 200)
    }

    func testOneTabFillsTheBar() {
        let widths = metrics.widths(count: 1, available: 600)
        XCTAssertEqual(widths.selected, 600)
        XCTAssertEqual(widths.content, 600)
    }

    func testSelectedTabKeepsReadableWidthWhenCrowded() {
        // 6 tabs in 1000: equal would be 166.7 < 196.
        let widths = metrics.widths(count: 6, available: 1000)
        XCTAssertEqual(widths.selected, 196)
        XCTAssertEqual(widths.normal, (1000 - 196) / 5, accuracy: 0.001)
        XCTAssertEqual(widths.content, 1000, accuracy: 0.001)
    }

    func testManyTabsScrollAtMinimumWidth() {
        let widths = metrics.widths(count: 100, available: 1000)
        XCTAssertEqual(widths.normal, 112)
        XCTAssertEqual(widths.selected, 196)
        XCTAssertEqual(widths.content, 196 + 99 * 112, accuracy: 0.001)
        XCTAssertGreaterThan(widths.content, 1000)
    }

    func testNarrowBarSelectedTabNeverWiderThanBar() {
        let widths = metrics.widths(count: 3, available: 150)
        XCTAssertEqual(widths.selected, 150)
        XCTAssertEqual(widths.normal, 112)
    }

    func testNoSelection() {
        let widths = metrics.widths(count: 20, available: 1000, hasSelection: false)
        XCTAssertEqual(widths.normal, 112)
        XCTAssertEqual(widths.selected, 112)
        XCTAssertEqual(widths.content, 2240)
        XCTAssertEqual(metrics.widths(count: 0, available: 1000).content, 0)
    }

    func testOrigins() {
        let widths = metrics.widths(count: 10, available: 1000)
        // Selected is index 3: tabs before it are normal, after it are shifted by the wider tab.
        XCTAssertEqual(metrics.origin(of: 0, selectedIndex: 3, widths: widths), 0)
        XCTAssertEqual(metrics.origin(of: 3, selectedIndex: 3, widths: widths), 3 * widths.normal, accuracy: 0.001)
        XCTAssertEqual(metrics.origin(of: 4, selectedIndex: 3, widths: widths), 3 * widths.normal + widths.selected, accuracy: 0.001)
        XCTAssertEqual(metrics.origin(of: 9, selectedIndex: 3, widths: widths) + widths.normal, widths.content, accuracy: 0.001)
    }

    func testRevealScrollsOnlyWhenNeeded() {
        let widths = metrics.widths(count: 50, available: 1000)
        // Visible already.
        XCTAssertNil(metrics.offsetToReveal(2, selectedIndex: 2, widths: widths, available: 1000, currentOffset: 0))
        // Far right: scrolls so the tab ends `margin` before the bar's edge.
        let offset = metrics.offsetToReveal(40, selectedIndex: 40, widths: widths, available: 1000, currentOffset: 0)
        let start = metrics.origin(of: 40, selectedIndex: 40, widths: widths)
        XCTAssertEqual(offset!, start + widths.selected + 24 - 1000, accuracy: 0.001)
        // Last tab: clamped to the end.
        let last = metrics.offsetToReveal(49, selectedIndex: 49, widths: widths, available: 1000, currentOffset: 0)
        XCTAssertEqual(last!, widths.content - 1000, accuracy: 0.001)
        // Back to the left.
        XCTAssertEqual(metrics.offsetToReveal(0, selectedIndex: 0, widths: widths, available: 1000, currentOffset: 2000), 0)
        // Bar doesn't scroll: nothing to do.
        let few = metrics.widths(count: 3, available: 1000)
        XCTAssertNil(metrics.offsetToReveal(2, selectedIndex: 2, widths: few, available: 1000, currentOffset: 0))
    }

    @MainActor
    func testZoomSteps() {
        XCTAssertEqual(KeyCommands.nextZoom(from: 1, direction: 1), 1.15)
        XCTAssertEqual(KeyCommands.nextZoom(from: 1, direction: -1), 0.85)
        XCTAssertEqual(KeyCommands.nextZoom(from: 3, direction: 1), 3)
        XCTAssertEqual(KeyCommands.nextZoom(from: 0.5, direction: -1), 0.5)
        XCTAssertEqual(KeyCommands.nextZoom(from: 1.6, direction: 0), 1)
        XCTAssertEqual(KeyCommands.nextZoom(from: 1.2, direction: 1), 1.25)
    }

    @MainActor
    func testKeyCommandsAreUnique() {
        var seen: Set<String> = []
        for command in KeyCommands.all {
            let key = "\(command.modifierFlags.rawValue)-\(command.input ?? "")"
            XCTAssertTrue(seen.insert(key).inserted, "duplicate shortcut \(command.title) \(key)")
        }
    }

    @MainActor
    func testTabTransferBetweenWindows() {
        let source = TabStore(sceneIdentifier: "test-source")
        let destination = TabStore(sceneIdentifier: "test-destination")
        let a = source.open(URL(string: "https://a.example")!, select: false, title: "A")
        let b = source.open(URL(string: "https://b.example")!, select: true, title: "B")
        destination.open(URL(string: "https://c.example")!, select: false, title: "C")
        source.detach(b)
        destination.attach(b, at: 0, select: false)
        XCTAssertEqual(source.tabs.map(\.title), ["A"])
        XCTAssertTrue(source.selected === a)
        XCTAssertEqual(destination.tabs.map(\.title), ["B", "C"])
        XCTAssertTrue(b.store === destination)
        // Moving isn't closing: nothing to reopen.
        XCTAssertTrue(RecentlyClosed.shared.entries(for: source).isEmpty)
    }
}
