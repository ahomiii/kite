import WebKit
import XCTest
@testable import Kite

/// Bugs fixed in the iPad's bars (also an iPhone on its side and the Duo's inner display),
/// and in switching between them and the iPhone's.
@MainActor
final class RegressionPadChromeTests: RegressionWindowTestCase {
    private let tall = "<body style='margin:0;height:4000px'><p>top</p>"

    private func atTop(_ tab: Tab) async -> Bool {
        await TestBrowser.wait(timeout: 8) {
            guard let scroll = tab.webView?.scrollView else { return false }
            return scroll.adjustedContentInset.top > 0 && abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) < 1
        }
    }

    private func offset(_ tab: Tab) -> String {
        tab.webView.map { "offset \($0.scrollView.contentOffset.y), inset \($0.scrollView.adjustedContentInset.top)" } ?? "no web view"
    }

    /// A page WebKit loaded in a background tab sits at offset 0, under the bars.
    func testPageLoadedInTheBackgroundStartsBelowTheBars() async throws {
        let browser = try makeBrowser(Self.wideSize)
        XCTAssertTrue(browser.chrome is PadChrome)
        await show("<p>first</p>", in: browser)
        let tab = await show(tall, as: "https://background.example/", in: browser, select: false)
        browser.store.select(tab)
        var settled = await atTop(tab)
        XCTAssertTrue(settled, offset(tab))
        await TestBrowser.wait(timeout: 8) { tab.webView.map { PageCover.hasPainted($0) } ?? false }
        await spin(0.4)
        // WebKit puts it there again as the load ends.
        tab.webView?.scrollView.contentOffset.y = 0
        browser.chrome?.selectedTab(tab, changed: .loading)
        settled = await atTop(tab)
        XCTAssertTrue(settled, "after the load: \(offset(tab))")
    }

    /// The tab bar appearing (a second tab) covered the top of the page.
    func testTopOfThePageStaysVisibleWhenTheTabBarAppears() async throws {
        let browser = try makeBrowser(Self.wideSize)
        browser.store.closeEverything()
        let tab = await show(tall, in: browser)
        for other in browser.store.visibleTabs where other !== tab { browser.store.close(other) }
        browser.view.layoutIfNeeded()
        var settled = await atTop(tab)
        XCTAssertTrue(settled, "one tab: \(offset(tab))")
        await spin(0.3)
        tab.webView?.scrollView.contentOffset.y = 0   // at its top, where WebKit leaves a page loaded behind the bars
        await spin(0.3)
        let before = browser.additionalSafeAreaInsets.top
        browser.store.open(URL(string: "about:blank#two"), select: false)
        _ = await TestBrowser.wait(timeout: 8) { browser.additionalSafeAreaInsets.top > before }
        XCTAssertGreaterThan(browser.additionalSafeAreaInsets.top, before, "the tab bar takes room")
        settled = await atTop(tab)
        XCTAssertTrue(settled, "with the tab bar: \(offset(tab))")
    }

    /// An iPad window going compact and back left the page's top under the bars.
    func testTopOfThePageStaysVisibleAcrossAChromeSwitch() async throws {
        let browser = try makeBrowser(Self.wideSize)
        let tab = await show(tall, in: browser)
        await spin(0.3)
        tab.webView?.scrollView.contentOffset.y = 0
        resize(browser, to: Self.phoneSize)
        XCTAssertTrue(browser.chrome is PhoneChrome)
        await spin(0.2)
        var settled = await atTop(tab)
        XCTAssertTrue(settled, "compact: \(offset(tab))")
        tab.webView?.scrollView.contentOffset.y = 0
        resize(browser, to: Self.wideSize)
        XCTAssertTrue(browser.chrome is PadChrome)
        await spin(0.2)
        settled = await atTop(tab)
        XCTAssertTrue(settled, "wide again: \(offset(tab))")
    }

    /// Suggestions were hard to read over a busy page: the open panel needs its own, nearly
    /// opaque surface.
    func testSuggestionsPanelIsNearlyOpaque() async throws {
        let browser = try makeBrowser(Self.wideSize)
        let chrome = try XCTUnwrap(browser.chrome as? PadChrome)
        let surface = try XCTUnwrap(Look.stored("panelSurface", of: chrome, as: UIView.self))
        XCTAssertEqual(surface.alpha, 0, "closed: glass alone")
        chrome.focusAddressBar()
        let opened = await TestBrowser.wait(timeout: 8) { surface.alpha == 1 }
        XCTAssertTrue(opened)
        for style in [UIUserInterfaceStyle.light, .dark] {
            let color = surface.backgroundColor?.resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
            XCTAssertGreaterThanOrEqual(color?.cgColor.alpha ?? 0, 0.8)
        }
        let list = try XCTUnwrap(Look.stored("suggestions", of: chrome, as: UIView.self))
        XCTAssertTrue(Look.frame(surface).insetBy(dx: -1, dy: -1).contains(Look.frame(list)), "behind the whole list: \(Look.frame(surface)), \(Look.frame(list))")
    }

    /// "Share…" in the page menu, only while the toolbar has no Share button.
    func testPageMenuListsShareOnlyWithoutTheButton() async throws {
        func menuListsShare(_ width: CGFloat) async throws -> (button: Bool, menu: Bool) {
            let browser = try makeBrowser(CGSize(width: width, height: 580))
            let tab = browser.store.open(URL(string: "https://page.example/"), select: true)
            browser.view.layoutIfNeeded()
            XCTAssertTrue(browser.chrome is PadChrome)
            let button = try XCTUnwrap(Look.find("shareButton", in: browser.view))
            let menu = Look.elements(PageMenu.menu(for: tab, in: browser))
            return (!button.isHidden, menu.contains { ($0 as? UIAction)?.accessibilityIdentifier == "menu.share" })
        }
        let wide = try await menuListsShare(951)
        XCTAssertTrue(wide.button)
        XCTAssertFalse(wide.menu, "the button is right there")
        let narrow = try await menuListsShare(600)
        XCTAssertFalse(narrow.button)
        XCTAssertTrue(narrow.menu)
    }

    /// The first row of the sidebar grew by the bars' safe area.
    func testSidebarRowsHaveOneHeight() async throws {
        let browser = try makeBrowser(Self.wideSize)
        let chrome = try XCTUnwrap(browser.chrome as? PadChrome)
        for page in 1...3 { browser.store.open(URL(string: "https://page.example/\(page)"), select: true) }   // the tab bar shows
        chrome.setSidebar(open: true, animated: false)
        browser.view.layoutIfNeeded()
        let list = try XCTUnwrap(Look.find("sidebarList", in: browser.view) as? UICollectionView)
        let filled = await TestBrowser.wait(timeout: 8) { list.layoutIfNeeded(); return list.visibleCells.count > 2 }
        XCTAssertTrue(filled)
        XCTAssertGreaterThan(list.safeAreaInsets.top, 0, "the list sits under the bars")
        await spin(0.2)
        list.layoutIfNeeded()
        let plain = list.indexPathsForVisibleItems.sorted().filter { $0.section == 0 }.compactMap { list.cellForItem(at: $0)?.bounds.height }
        XCTAssertGreaterThan(plain.count, 1)
        XCTAssertEqual(try XCTUnwrap(plain.first), try XCTUnwrap(plain.last), accuracy: 1, "\(plain)")
    }

    /// Site icons kept their own size in the suggestions, cut off by the tile or lost in it.
    func testSuggestionIconsFitTheirTile() throws {
        let cell = PadSuggestionCell(style: .default, reuseIdentifier: nil)
        cell.frame = CGRect(x: 0, y: 0, width: 500, height: 52)
        cell.configure(Suggestion(kind: .history, title: "Page", url: URL(string: "https://page.example/")), query: "pa", highlighted: false)
        cell.layoutIfNeeded()
        let icon = try XCTUnwrap(Look.stored("icon", of: cell, as: UIImageView.self))
        let tile = try XCTUnwrap(icon.superview)
        XCTAssertEqual(icon.contentMode, .scaleAspectFit, "a site's icon is scaled")
        XCTAssertTrue(tile.bounds.insetBy(dx: 1, dy: 1).contains(icon.frame), "inside the tile, with room around it")
        XCTAssertEqual(icon.bounds.width, icon.bounds.height)
        XCTAssertGreaterThan(icon.bounds.width, 12)
    }

    /// A second fold while the bars were being swapped was dropped: the wrong bars stayed.
    func testAFoldDuringAChromeSwapIsNotLost() throws {
        let browser = try makeBrowser(Self.phoneSize)
        XCTAssertTrue(browser.chrome is PhoneChrome)
        // The view goes back to its old size in the middle of the swap: at the new bars' first
        // layout. Each size is told by hand, so no later layout of UIKit's hides a lost one.
        func fold(_ size: CGSize) {
            browser.view.frame = CGRect(origin: .zero, size: size)
            browser.viewDidLayoutSubviews()
        }
        var folded = false
        let stubs = MethodStubs()
        defer { stubs.restore() }
        typealias Layout = @convention(c) (UIViewController, Selector) -> Void
        var original: Layout?
        let block: @convention(block) (UIViewController) -> Void = { controller in
            original?(controller, #selector(UIViewController.viewDidLayoutSubviews))
            guard !folded, controller is PadChrome, controller.parent === browser,
                  Look.stored("installingChrome", of: browser, as: Bool.self) == true else { return }
            folded = true
            fold(Self.phoneSize)
        }
        original = unsafeBitCast(try stubs.replace(PadChrome.self, "viewDidLayoutSubviews", with: block), to: Layout.self)
        fold(Self.wideSize)
        XCTAssertTrue(folded, "the second fold came during the swap")
        XCTAssertEqual(browser.view.bounds.size, Self.phoneSize)
        XCTAssertTrue(browser.chrome is PhoneChrome, "the bars of the size the window has now")
        XCTAssertEqual(browser.children.filter { $0 is PhoneChrome || $0 is PadChrome }.count, 1)
    }

    /// Find on Page went with the keyboard when the phone folded, and stayed away.
    func testFindOnPageComesBackAfterAFold() async throws {
        let browser = try makeBrowser(CGSize(width: 466, height: 678))
        let tab = await show("<p>needle in a haystack</p>", in: browser)
        let find = try XCTUnwrap(tab.webView?.findInteraction)
        FindOnPage.present(in: browser, query: "needle")
        let shown = await TestBrowser.wait(timeout: 10) { find.isFindNavigatorVisible }
        try XCTSkipUnless(shown, "no find bar in this window")
        XCTAssertEqual(find.searchText, "needle")
        await spin(0.6)   // dismissed while it still slides in, UIKit's layout can raise
        // What a fold does: the keyboard goes, and the find bar with it, as the window resizes.
        NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: nil)
        find.dismissFindNavigator()
        await TestBrowser.wait(timeout: 0.8) { !find.isFindNavigatorVisible }
        resize(browser, to: Self.wideSize)
        XCTAssertFalse(find.isFindNavigatorVisible)
        let back = await TestBrowser.wait(timeout: 10) { find.isFindNavigatorVisible }
        XCTAssertTrue(back, "the find bar is back")
        XCTAssertEqual(find.searchText, "needle", "with its text")
        await spin(0.6)
        find.dismissFindNavigator()
        await spin(0.4)
    }
}
