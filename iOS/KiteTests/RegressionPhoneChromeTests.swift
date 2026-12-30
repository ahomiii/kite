import WebKit
import XCTest
@testable import Kite

/// Bugs fixed in the iPhone's bars: the address pill, the bottom bar, what is behind the
/// status bar, the tabs button's menu.
@MainActor
final class RegressionPhoneChromeTests: RegressionWindowTestCase {
    private func pill(width: CGFloat, showing url: String?) -> PhoneAddressPill {
        let pill = PhoneAddressPill(frame: CGRect(x: 0, y: 0, width: width, height: 48))
        if let url { pill.show(tab: Tab(url: URL(string: url), isPrivate: false)) } else { pill.show(tab: nil) }
        pill.layoutIfNeeded()
        return pill
    }

    private func hostLabel(_ pill: PhoneAddressPill) throws -> UILabel { try XCTUnwrap(Look.stored("hostLabel", of: pill, as: UILabel.self)) }

    /// The collapsed bar drew the site smaller but laid it out for the full size: "wikipedi…".
    func testCollapsedPillShowsTheWholeSite() throws {
        for site in ["wikipedia.org", "news.ycombinator.com"] {
            let pill = pill(width: 300, showing: "https://\(site)/")
            let label = try hostLabel(pill)
            XCTAssertEqual(label.text, site)
            pill.isCollapsed = true
            pill.frame.size = CGSize(width: pill.collapsedWidth(), height: 28)
            pill.layoutIfNeeded()
            XCTAssertGreaterThanOrEqual(label.bounds.width, label.sizeThatFits(CGSize(width: 1000, height: 40)).width, "\(site) is not cut off")
        }
    }

    /// An empty tab's placeholder may shrink a little to fit, and nothing is there to reload.
    func testBlankPillShrinksItsPlaceholderAndHidesReload() throws {
        let blank = pill(width: 222, showing: nil)
        let label = try hostLabel(blank)
        let needed = label.sizeThatFits(CGSize(width: 1000, height: 48)).width
        XCTAssertTrue(label.adjustsFontSizeToFitWidth)
        XCTAssertGreaterThanOrEqual(label.bounds.width, needed * label.minimumScaleFactor)
        XCTAssertEqual(blank.reloadButton.alpha, 0, "nothing to reload on an empty tab")
        XCTAssertFalse(blank.reloadButton.isUserInteractionEnabled)

        let page = pill(width: 222, showing: "https://page.example/")
        XCTAssertEqual(page.reloadButton.alpha, 1)
        XCTAssertFalse(try hostLabel(page).adjustsFontSizeToFitWidth, "a site keeps its size")
    }

    /// The placeholder kept clear of the hidden reload button, and lost its end.
    func testBlankPillUsesTheRoomOfTheHiddenReloadButton() throws {
        let pill = pill(width: 222, showing: nil)
        let label = try hostLabel(pill)
        let end = label.convert(CGPoint(x: label.bounds.maxX, y: 0), to: pill).x
        XCTAssertGreaterThan(end, pill.reloadButton.frame.minX, "the text runs into the empty button's room")
        XCTAssertLessThanOrEqual(end, pill.bounds.width)
    }

    private final class Touch: UITouch {
        var on: UIView?
        override var view: UIView? { on }
    }

    /// A tap on the page menu or reload started editing the address as well.
    func testTapsOnThePillsButtonsDoNotEdit() throws {
        let pill = pill(width: 300, showing: "https://page.example/")
        let tap = try XCTUnwrap(pill.gestureRecognizers?.first { $0 is UITapGestureRecognizer && $0.delegate === pill })
        func edits(_ view: UIView) -> Bool {
            let touch = Touch()
            touch.on = view
            return tap.delegate?.gestureRecognizer?(tap, shouldReceive: touch) ?? true
        }
        XCTAssertFalse(edits(pill.menuButton))
        XCTAssertFalse(edits(pill.reloadButton))
        XCTAssertFalse(edits(try XCTUnwrap(pill.menuButton.imageView)), "nor on the button's picture")
        XCTAssertTrue(edits(pill.glass), "the rest of the pill edits")
        XCTAssertTrue(edits(try hostLabel(pill)))
    }

    /// The glass of the back button, the pill and the tabs button melted into one shape.
    func testBarPiecesStaySeparateGlassAtRest() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("no Liquid Glass") }
        let browser = try makeBrowser()
        let chrome = try XCTUnwrap(browser.chrome as? PhoneChrome)
        browser.view.layoutIfNeeded()
        let back = try XCTUnwrap(Look.stored("backButton", of: chrome, as: KiteGlassButton.self))
        let tabs = try XCTUnwrap(Look.stored("tabsButton", of: chrome, as: KiteGlassButton.self))
        let gap = min(chrome.pill.frame.minX - back.frame.maxX, tabs.frame.minX - chrome.pill.frame.maxX)
        XCTAssertGreaterThan(gap, 0)
        let container = try XCTUnwrap(sequence(first: chrome.pill as UIView, next: \.superview).lazy
            .compactMap { ($0 as? UIVisualEffectView)?.effect as? UIGlassContainerEffect }.first)
        XCTAssertLessThan(container.spacing, gap, "glass merges when it is closer than the container's spacing")
    }

    /// The bottom bar floated above a page's keyboard; Safari's goes under it.
    func testBottomBarGoesUnderThePagesKeyboard() async throws {
        let browser = try makeBrowser()
        await show("<p>form</p>", in: browser)
        let chrome = try XCTUnwrap(browser.chrome as? PhoneChrome)
        let window = try XCTUnwrap(browser.view.window)
        XCTAssertLessThan(Look.frame(chrome.pill).maxY, window.bounds.height, "on screen without a keyboard")
        let screen = window.screen.bounds
        func keyboard(_ name: Notification.Name, top: CGFloat) {
            NotificationCenter.default.post(name: name, object: nil, userInfo: [
                UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: top, width: screen.width, height: 336),
                UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
            ])
        }
        keyboard(UIResponder.keyboardWillChangeFrameNotification, top: screen.height - 336)
        XCTAssertGreaterThanOrEqual(Look.frame(chrome.pill).minY, window.bounds.height, "under the page's keyboard")
        keyboard(UIResponder.keyboardWillHideNotification, top: screen.height)
        XCTAssertLessThan(Look.frame(chrome.pill).maxY, window.bounds.height, "back when it goes")
    }

    /// The strip behind the status bar has the page's theme-color, and follows a navigation.
    func testStatusBarStripHasThePagesColour() async throws {
        let browser = try makeBrowser()
        let tab = await show("<meta name=theme-color content='#ff0000'><body style='background:#0000ff'>one", in: browser)
        let chrome = try XCTUnwrap(browser.chrome as? PhoneChrome)
        let strip = try XCTUnwrap(Look.stored("statusBackdrop", of: chrome, as: UIView.self))
        func shows(_ color: [CGFloat]) async -> Bool {
            await TestBrowser.wait(timeout: 10) { !strip.isHidden && zip(Look.rgba(strip.backgroundColor), color).allSatisfy { abs($0 - $1) < 0.02 } }
        }
        let theme = await shows([1, 0, 0, 1])
        XCTAssertTrue(theme, "the page's theme-color, not \(Look.rgba(strip.backgroundColor))")
        await TestBrowser.load(tab, html: "<meta name=theme-color content='#00ff00'><body>two", as: "https://page.example/two", settle: 0.1)
        let next = await shows([0, 1, 0, 1])
        XCTAssertTrue(next, "the next page's, not \(Look.rgba(strip.backgroundColor))")
    }

    /// "Close All 4 Tabs" counted the pinned tabs that stay open.
    func testCloseAllCountsOnlyTheTabsItCloses() async throws {
        let browser = try makeBrowser()
        let store = browser.store
        for index in 0..<4 { store.open(URL(string: "about:blank#\(index)"), select: false) }
        store.setPinned(store.visibleTabs[0], true)
        let closing = store.visibleTabs.filter { !$0.isPinned }.count
        XCTAssertGreaterThan(closing, 1)
        func closeAll(_ id: String) throws -> [String] {
            let button = try XCTUnwrap(Look.find(id, in: browser.view) as? UIButton)
            return Look.titles(button.menu).filter { $0.hasPrefix("Close All") }
        }
        XCTAssertEqual(try closeAll("tabs"), ["Close All \(closing) Tabs"])
        resize(browser, to: Self.wideSize)
        XCTAssertTrue(browser.chrome is PadChrome)
        XCTAssertEqual(try closeAll("tabsButton"), ["Close All \(closing) Tabs"])
        store.closeAll(isPrivate: false)
        XCTAssertEqual(store.visibleTabs.filter(\.isPinned).count, 1)
    }

    /// Opening any menu brought up the software keyboard: UIKit asks the first responder
    /// whether it is editable, and no answer means it needs a keyboard (iOS 27).
    func testTheBrowserAsFirstResponderIsNotEditable() throws {
        let browser = try makeBrowser()
        XCTAssertTrue(browser.canBecomeFirstResponder)
        XCTAssertTrue(browser.responds(to: NSSelectorFromString("isEditable")))
        XCTAssertEqual(browser.value(forKey: "isEditable") as? Bool, false)
    }
}
