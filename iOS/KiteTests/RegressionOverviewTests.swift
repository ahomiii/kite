import WebKit
import XCTest
@testable import Kite

/// Bugs fixed in the tab overview: its cells, its place after a fold, its top buttons, the
/// zoom, and the names of its lists.
@MainActor
final class RegressionOverviewTests: RegressionWindowTestCase {
    /// `count` tabs that never load, in a browser of its own, and their overview in a window.
    private func overview(tabs count: Int, size: CGSize = phoneSize) throws -> (BrowserViewController, TabOverviewController, UICollectionView) {
        let browser = try makeBrowser(size)
        browser.store.closeEverything()
        for index in 0..<count { browser.store.open(URL(string: "about:blank#\(index)"), select: false, title: "Tab \(index)") }
        let overview = TabOverviewController(browser: browser)
        try host(overview, size: size)
        let grid = try XCTUnwrap(Look.find("tabGrid", in: overview.view) as? UICollectionView)
        grid.layoutIfNeeded()
        return (browser, overview, grid)
    }

    private func cell(of tab: Tab, in grid: UICollectionView) -> UICollectionViewCell? {
        grid.visibleCells.first { ($0 as? TabOverviewCell)?.tabID == tab.id || ($0 as? TabOverviewPinnedCell)?.tabID == tab.id }
    }

    /// Pinning a tab turned its card into a tile's cell in place, which came out broken.
    func testPinningSwapsTheCardForATile() async throws {
        let (browser, _, grid) = try overview(tabs: 4)
        let tab = browser.store.visibleTabs[1]
        XCTAssertTrue(cell(of: tab, in: grid) is TabOverviewCell)
        browser.store.setPinned(tab, true)
        let pinned = await TestBrowser.wait(timeout: 8) { grid.layoutIfNeeded(); return self.cell(of: tab, in: grid) is TabOverviewPinnedCell }
        XCTAssertTrue(pinned, "a tile")
        browser.store.setPinned(tab, false)
        let card = await TestBrowser.wait(timeout: 8) { grid.layoutIfNeeded(); return self.cell(of: tab, in: grid) is TabOverviewCell }
        XCTAssertTrue(card, "a card again")
    }

    /// After folding, the card of the page on screen was somewhere out of view.
    func testTheCurrentCardStaysInViewAcrossAFold() async throws {
        for (from, to) in [(Self.phoneSize, Self.wideSize), (Self.wideSize, Self.phoneSize)] {
            let (browser, overview, grid) = try overview(tabs: 40, size: from)
            let tab = browser.store.visibleTabs[23]
            browser.store.select(tab)
            await spin(0.1)
            func inView() -> Bool {
                guard let cell = cell(of: tab, in: grid) else { return false }
                return grid.bounds.inset(by: grid.adjustedContentInset).insetBy(dx: -1, dy: -1).contains(CGPoint(x: cell.frame.midX, y: cell.frame.midY))
            }
            XCTAssertNotNil(overview.cardFrame(for: tab.id, in: overview.view), "scrolled to its card")
            // Its card near the bottom, as after some scrolling.
            let row = try XCTUnwrap(cell(of: tab, in: grid)).frame
            grid.contentOffset.y = row.maxY - grid.bounds.height + grid.adjustedContentInset.bottom + 4
            grid.layoutIfNeeded()
            XCTAssertTrue(inView(), "\(from)")
            overview.view.window?.frame = CGRect(origin: .zero, size: to)
            overview.view.window?.layoutIfNeeded()
            await spin(0.1)
            let kept = await TestBrowser.wait(timeout: 1) { grid.layoutIfNeeded(); return inView() }
            XCTAssertTrue(kept, "still in view at \(to)")
        }
    }

    /// Without a status bar above (the Duo's displays) the top buttons touched the edge.
    func testTopButtonsClearTheEdgeWithoutAStatusBar() throws {
        let (_, overview, _) = try overview(tabs: 2)
        let more = try XCTUnwrap(Look.find("overviewMore", in: overview.view))
        XCTAssertGreaterThan(overview.view.safeAreaInsets.top, 20, "this display has a status bar")
        XCTAssertEqual(Look.frame(more).minY, overview.view.safeAreaInsets.top + 4, accuracy: 1, "right under it")
        overview.additionalSafeAreaInsets.top = -overview.view.safeAreaInsets.top
        overview.view.setNeedsLayout()
        overview.view.layoutIfNeeded()
        XCTAssertEqual(overview.view.safeAreaInsets.top, 0)
        XCTAssertGreaterThanOrEqual(Look.frame(more).minY, 12)
    }

    /// The overview brought in by a finger, held at `progress` (0: the page, 1: the card).
    private func zoom(_ body: (TabOverviewTransition, BrowserViewController, TabOverviewController) async throws -> Void) async throws {
        let browser = try makeBrowser()
        await show("<body style='background:#ff0000'>page", in: browser)
        let transition = try XCTUnwrap(TabOverviewController.presentInteractively(from: browser))
        transition.update(translation: .zero)
        let ready = await TestBrowser.wait(timeout: 8) { Look.stored("chromeView", of: transition, as: UIView.self) != nil }
        XCTAssertTrue(ready, "the bars ride above the zoom")
        let overview = try XCTUnwrap(browser.presentedViewController as? TabOverviewController)
        try await body(transition, browser, overview)
        transition.end(translation: .zero, velocity: .zero, cancelled: true)
        _ = await TestBrowser.wait(timeout: 10) { browser.presentedViewController == nil }
    }

    /// The bars, faded to nothing during the zoom, still took touches.
    func testFadedBarsTakeNoTouchesDuringTheZoom() async throws {
        try await zoom { transition, browser, _ in
            let bars = try XCTUnwrap(browser.chrome?.view)
            transition.update(translation: .zero)
            XCTAssertEqual(bars.alpha, 1, accuracy: 0.01)
            XCTAssertTrue(bars.isUserInteractionEnabled, "the page still on screen: the bars work")
            transition.update(translation: CGPoint(x: 0, y: -2000))
            XCTAssertLessThan(bars.alpha, 0.05)
            XCTAssertFalse(bars.isUserInteractionEnabled)
        }
        // (A cancelled zoom gives them back.)
    }

    /// Fading views to fully hidden inside the zoom made UIKit start every subview's own show
    /// and hide animation in its first frame: 1-2 dropped frames each way. They stay just
    /// above the 1 % where a view counts as hidden.
    func testTheZoomNeverHidesAViewCompletely() async throws {
        try await zoom { transition, browser, overview in
            let bars = try XCTUnwrap(browser.chrome?.view)
            let grid = try XCTUnwrap(Look.find("tabGrid", in: overview.view))
            let background = try XCTUnwrap(Look.stored("background", of: overview, as: UIView.self))
            for y in [0.0, -2000] {
                transition.update(translation: CGPoint(x: 0, y: y))
                for (name, view) in [("bars", bars), ("grid", grid), ("background", background)] {
                    XCTAssertGreaterThan(view.alpha, 0.01, "\(name) at \(y)")
                }
            }
        }
    }

    /// An empty list was called "0 Tabs"; choosing it opens the start page.
    func testAnEmptyListIsCalledStartPage() throws {
        let store = TabStore(sceneIdentifier: "regression-\(UUID().uuidString)")
        XCTAssertEqual(TabGroupNames.title(of: nil, in: store), "Start Page")
        store.open(URL(string: "about:blank#1"), select: false)
        XCTAssertEqual(TabGroupNames.title(of: nil, in: store), "1 Tab")
        store.closeEverything()
    }
}
