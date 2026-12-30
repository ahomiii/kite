import XCTest
@testable import Kite

/// The iPad chrome laid out in windows of different sizes, whatever the device: the
/// iPhone Duo's inner display (669 × 951 pt, phone idiom), an iPhone in landscape (short,
/// with the sensor housing at the side), an iPad mini, a 13" iPad.
@MainActor
final class PadChromeLayoutTests: XCTestCase {
    private var windows: [UIWindow] = []

    override func tearDown() {
        for window in windows { window.isHidden = true }
        windows = []
        super.tearDown()
    }

    /// A window `size` wide with regular width forced, so the browser picks the iPad chrome.
    /// `phone`: phone idiom and compact height, inside a parent that adds `safeArea` (the
    /// sensor housing and home indicator of an iPhone on its side).
    private func browser(_ size: CGSize, tabs: Int, phone: Bool = false, safeArea: UIEdgeInsets = .zero) -> BrowserViewController {
        let store = TabStore(sceneIdentifier: "pad-layout-\(UUID().uuidString)")
        for index in 0..<tabs {
            store.open(URL(string: "https://site\(index).example/")!, select: index == 1, title: "Site number \(index) with a long title")
        }
        let browser = BrowserViewController(store: store)
        browser.traitOverrides.horizontalSizeClass = .regular
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        if phone {
            browser.traitOverrides.userInterfaceIdiom = .phone
            browser.traitOverrides.verticalSizeClass = .compact
            let parent = UIViewController()
            parent.additionalSafeAreaInsets = safeArea
            parent.addChild(browser)
            parent.view.addSubview(browser.view)
            browser.didMove(toParent: parent)
            window.rootViewController = parent
            parent.view.frame = window.bounds
            browser.view.frame = parent.view.bounds
        } else {
            window.rootViewController = browser
        }
        // Without animation: on a phone (the Duo) the browser starts at the screen's portrait
        // size with the bottom bar, and a cross-fade would leave it on screen for a moment.
        UIView.performWithoutAnimation {
            window.isHidden = false
            browser.view.setNeedsLayout()
            browser.view.layoutIfNeeded()
            browser.chrome?.view.layoutIfNeeded()
        }
        windows.append(window)
        return browser
    }

    private func find(_ id: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == id { return view }
        for sub in view.subviews { if let found = find(id, in: sub) { return found } }
        return nil
    }

    private func frame(_ id: String, _ browser: BrowserViewController) -> CGRect? {
        guard let view = find(id, in: browser.view), !view.isHidden, view.window != nil else { return nil }
        return view.convert(view.bounds, to: nil)
    }

    @discardableResult
    private func checkToolbar(_ size: CGSize, phone: Bool = false, safeArea: UIEdgeInsets = .zero,
                              file: StaticString = #filePath, line: UInt = #line) -> BrowserViewController {
        let browser = browser(size, tabs: 8, phone: phone, safeArea: safeArea)
        XCTAssertTrue(browser.chrome is PadChrome, "regular width: the iPad chrome", file: file, line: line)
        let ids = ["sidebarButton", "backButton", "addressField", "shareButton", "newTabButton", "tabsButton"]
        let frames = ids.compactMap { id in frame(id, browser).map { (id, $0) } }
        let bounds = browser.view.bounds.inset(by: UIEdgeInsets(top: 0, left: safeArea.left, bottom: 0, right: safeArea.right))
        for (id, rect) in frames {
            XCTAssertTrue(bounds.contains(rect), "\(id) \(rect) inside \(bounds)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(rect.height, 32, "\(id) hit target", file: file, line: line)
        }
        for (index, (a, ra)) in frames.enumerated() {
            for (b, rb) in frames.dropFirst(index + 1) {
                XCTAssertFalse(ra.insetBy(dx: 1, dy: 1).intersects(rb.insetBy(dx: 1, dy: 1)), "\(a) overlaps \(b)", file: file, line: line)
            }
        }
        let field = frames.first { $0.0 == "addressField" }?.1
        XCTAssertGreaterThanOrEqual(field?.width ?? 0, 260, "the field keeps a usable width", file: file, line: line)
        let tabBar = frame("tabBar", browser)
        XCTAssertNotNil(tabBar, file: file, line: line)
        if let tabBar {
            XCTAssertTrue(bounds.contains(tabBar), file: file, line: line)
            XCTAssertGreaterThan(tabBar.minY, field?.maxY ?? 0, "tab bar under the toolbar", file: file, line: line)
        }
        return browser
    }

    func testDuoInnerDisplayPortraitAndLandscape() {
        checkToolbar(CGSize(width: 669, height: 951))
        checkToolbar(CGSize(width: 951, height: 669))
    }

    /// iPhone 17 Pro (874 × 402, sensor housing 62 pt at each side) and iPhone SE (667 × 375)
    /// on their side: Safari's slimmer bars, everything clear of the sensor housing, and the
    /// bars sliding away (the host left at the top) and back without moving the page.
    func testPhoneLandscape() {
        let pro = checkToolbar(CGSize(width: 874, height: 402), phone: true,
                               safeArea: UIEdgeInsets(top: 0, left: 62, bottom: 21, right: 62))
        checkToolbar(CGSize(width: 667, height: 375), phone: true)
        guard let chrome = pro.chrome as? PadChrome, let field = frame("addressField", pro), let tabBar = frame("tabBar", pro) else {
            return XCTFail("iPad chrome on a phone in landscape")
        }
        XCTAssertEqual(field.height, 36)
        XCTAssertEqual(tabBar.height, 30)
        XCTAssertEqual(tabBar.maxY - field.minY, 72, "short bars: 36 pt controls, 6 below, a 30 pt track")
        let insets = pro.additionalSafeAreaInsets
        chrome.setBarsCollapsed(true, animated: false)
        XCTAssertTrue(chrome.barsCollapsed)
        XCTAssertLessThanOrEqual(frame("addressField", pro)?.maxY ?? 0, 0, "the toolbar slid away")
        XCTAssertLessThanOrEqual(frame("tabBar", pro)?.maxY ?? 0, 0, "the tab bar slid away")
        XCTAssertNotNil(frame("collapsedHost", pro))
        XCTAssertEqual(pro.additionalSafeAreaInsets, insets, "the page keeps its insets")
        chrome.setBarsCollapsed(false, animated: false)
        XCTAssertEqual(frame("addressField", pro), field)
    }

    /// Tall windows never collapse their bars (iPad Safari keeps them).
    func testTallWindowKeepsItsBars() {
        let browser = browser(CGSize(width: 1032, height: 1376), tabs: 3)
        let chrome = browser.chrome as? PadChrome
        chrome?.setBarsCollapsed(true, animated: false)
        XCTAssertEqual(chrome?.barsCollapsed, false)
    }

    func testIPadWidths() {
        checkToolbar(CGSize(width: 744, height: 1133))
        checkToolbar(CGSize(width: 1032, height: 1376))
        checkToolbar(CGSize(width: 1376, height: 1032))
    }

    /// Narrower than the Duo, share collapses first (it stays in the page menu); the Duo's
    /// 669 pt still has room for everything.
    func testNarrowWindowCollapsesShareFirst() {
        let narrow = browser(CGSize(width: 600, height: 900), tabs: 3)
        XCTAssertNil(frame("shareButton", narrow))
        XCTAssertNotNil(frame("newTabButton", narrow))
        XCTAssertNotNil(frame("tabsButton", narrow))
        let duo = browser(CGSize(width: 669, height: 951), tabs: 3)
        XCTAssertNotNil(frame("shareButton", duo))
    }

    /// The chrome keeps no state of its own: rebuilt (compact and back), it shows the same
    /// tabs, the same selection and the sidebar as it was.
    func testChromeRebuiltFromTheModel() {
        let browser = browser(CGSize(width: 1032, height: 1376), tabs: 5)
        let store = browser.store
        let selected = store.selected
        (browser.chrome as? PadChrome)?.setSidebar(open: true, animated: false)
        browser.traitOverrides.horizontalSizeClass = .compact
        browser.view.layoutIfNeeded()
        XCTAssertFalse(browser.chrome is PadChrome)
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.view.layoutIfNeeded()
        guard let chrome = browser.chrome as? PadChrome else { return XCTFail("iPad chrome back") }
        chrome.viewDidAppear(false)
        XCTAssertTrue(store.selected === selected)
        XCTAssertTrue(chrome.isSidebarOpen, "the sidebar comes back open")
        let tabBar = find("tabBar", in: browser.view) as? UICollectionView
        tabBar?.layoutIfNeeded()
        XCTAssertEqual(tabBar?.numberOfItems(inSection: 0), 5)
        chrome.setSidebar(open: false, animated: false)
    }

    func testShortcutsWithoutMenuBar() {
        // Without a menu bar (iPhone, iPhone Duo) the browser answers every shortcut itself.
        let browser = browser(CGSize(width: 669, height: 951), tabs: 2)
        let commands = KeyCommands.commands(for: browser)
        XCTAssertEqual(commands.isEmpty, KeyCommands.hasMenuBar)
        XCTAssertTrue(KeyCommands.all.contains { $0.input == "p" && $0.modifierFlags == .command })
        XCTAssertTrue(KeyCommands.all.contains { $0.input == "w" && $0.modifierFlags == [.command, .alternate] })
    }

    /// Pictures of the sizes the iPad simulator can't show (a narrow window, an iPhone on its
    /// side) with real pages, for a person to look at. Only with TEST_RUNNER_KITE_PAD_RENDER=1
    /// in xcodebuild's environment; the PNGs go to $KITE_SHOTS.
    func testRenderSizes() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["KITE_PAD_RENDER"] == "1", let directory = environment["KITE_SHOTS"],
              let scene = UIApplication.shared.connectedScenes.first(where: { $0 is UIWindowScene }) as? UIWindowScene else {
            throw XCTSkip("rendering is opt-in")
        }
        let sites = ["https://www.wikipedia.org/", "https://www.apple.com/", "https://github.com/", "https://news.ycombinator.com/"]
        let sizes: [(String, CGSize, Bool, UIEdgeInsets)] = [
            ("narrow-window", CGSize(width: 669, height: 951), false, .zero),
            ("iphone-landscape", CGSize(width: 874, height: 402), true, UIEdgeInsets(top: 0, left: 62, bottom: 21, right: 62)),
        ]
        for (name, size, phone, safeArea) in sizes {
            let store = TabStore(sceneIdentifier: "pad-render-\(UUID().uuidString)")
            for (index, site) in sites.enumerated() { store.open(URL(string: site)!, select: index == 1) }
            let browser = BrowserViewController(store: store)
            browser.traitOverrides.horizontalSizeClass = .regular
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
            if phone {
                browser.traitOverrides.userInterfaceIdiom = .phone
                browser.traitOverrides.verticalSizeClass = .compact
                let parent = UIViewController()
                parent.additionalSafeAreaInsets = safeArea
                parent.addChild(browser)
                parent.view.addSubview(browser.view)
                browser.didMove(toParent: parent)
                window.rootViewController = parent
                parent.view.frame = window.bounds
                browser.view.frame = parent.view.bounds
            } else {
                window.rootViewController = browser
            }
            window.windowLevel = .alert + 1
            window.isHidden = false
            windows.append(window)
            RunLoop.main.run(until: Date().addingTimeInterval(8))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let url = URL(fileURLWithPath: directory).appendingPathComponent("pad-render-\(name).png")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try XCTUnwrap(image.pngData()).write(to: url)
            window.isHidden = true
        }
    }
}
