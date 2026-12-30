import XCTest
@testable import Kite

/// The iPhone chrome: which chrome a window gets (iPhone, iPhone Duo outer and inner
/// displays, iPad), the bar's metrics, and state surviving a switch between chromes.
@MainActor
final class PhoneChromeTests: XCTestCase {
    private let compact = UITraitCollection(horizontalSizeClass: .compact)
    private let regular = UITraitCollection(horizontalSizeClass: .regular)

    func testChromeChoiceFollowsTheWindow() {
        func pad(_ traits: UITraitCollection, _ width: CGFloat, _ height: CGFloat) -> Bool {
            BrowserViewController.usesPadChrome(traits, size: CGSize(width: width, height: height))
        }
        XCTAssertFalse(pad(compact, 402, 874), "iPhone 17 Pro portrait: bottom bar")
        XCTAssertTrue(pad(compact, 874, 402), "iPhone 17 Pro landscape: Safari's tab bar layout")
        XCTAssertTrue(pad(regular, 956, 440), "iPhone Pro Max landscape")
        XCTAssertFalse(pad(compact, 466, 678), "Duo outer display")
        XCTAssertTrue(pad(compact, 678, 466), "Duo outer display on its side: landscape, like any iPhone")
        XCTAssertFalse(pad(compact, 669, 951), "a tall compact window: bottom bar")
        XCTAssertTrue(pad(regular, 669, 951), "a tall regular window (iPad split view): Safari's iPad layout")
        XCTAssertTrue(pad(compact, 951, 669), "Duo inner display (951 x 669 however it is held)")
        XCTAssertTrue(pad(regular, 951, 669))
        XCTAssertTrue(pad(regular, 834, 1194), "iPad portrait")
        XCTAssertFalse(pad(compact, 320, 1000), "narrow iPad window")
        XCTAssertFalse(pad(regular, 507, 700), "a regular window too narrow for the tab bar")
    }

    func testBarMetricsMatchSafari() {
        let phone = UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)
        XCTAssertEqual(PhoneChrome.barEdge(phone), 34)
        let (x0, x1) = PhoneChrome.barSpan(width: 402, safe: phone, editing: false)
        XCTAssertEqual(x0, 34, "Safari's back button sits at x 34")
        XCTAssertEqual(x1, 368, "and its tabs button ends at 368")
        let (e0, e1) = PhoneChrome.barSpan(width: 402, safe: phone, editing: true)
        XCTAssertEqual(e0, 8)
        XCTAssertEqual(e1, 394)
        // A wide window with the bar (a narrow iPad window turned upright): a maximum width, centered.
        let (w0, w1) = PhoneChrome.barSpan(width: 669, safe: phone, editing: false)
        XCTAssertEqual(w1 - w0, Design.phoneBarMaxWidth)
        XCTAssertEqual((w0 + w1) / 2, 669 / 2)
        // No home indicator: 10 pt from the edges.
        XCTAssertEqual(PhoneChrome.barEdge(.zero), 10)
    }

    /// The Duo's outer display has a sensor column down its right side: the round buttons
    /// go there (as in Safari); ordinary insets and landscape notches don't count.
    func testSensorColumnTakesTheButtons() {
        XCTAssertEqual(PhoneChrome.sideRail(UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 84)), 84)
        XCTAssertEqual(PhoneChrome.sideRail(UIEdgeInsets(top: 59, left: 84, bottom: 34, right: 0)), -84)
        XCTAssertNil(PhoneChrome.sideRail(UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)))
        XCTAssertNil(PhoneChrome.sideRail(UIEdgeInsets(top: 0, left: 62, bottom: 21, right: 62)), "landscape notch on both sides")
    }

    // MARK: Switching chromes

    private var window: UIWindow?
    private var previousKey: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        previousKey?.makeKey()
    }

    private func host(_ browser: BrowserViewController, size: CGSize) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = browser
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        self.window = window
    }

    private func resize(to size: CGSize) {
        window?.frame = CGRect(origin: .zero, size: size)
        window?.layoutIfNeeded()
        browser?.view.layoutIfNeeded()
    }

    private weak var browser: BrowserViewController?

    private func spin(_ seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    func testSwitchKeepsTabsAndTheFocusedAddress() async throws {
        let store = TabStore(sceneIdentifier: "phone-chrome-\(UUID().uuidString)")
        let browser = BrowserViewController(store: store)
        self.browser = browser
        try host(browser, size: CGSize(width: 402, height: 874))
        XCTAssertTrue(browser.chrome is PhoneChrome)
        store.open(URL(string: "about:blank#one"), select: false)
        store.open(URL(string: "about:blank#two"), select: false)
        let ids = store.visibleTabs.map(\.id)
        let selected = store.selected?.id

        browser.chrome?.focusAddressBar()
        await spin(0.3)
        let phone = try XCTUnwrap(browser.chrome as? PhoneChrome)
        XCTAssertTrue(phone.pill.textField.isFirstResponder)
        phone.pill.textField.text = "kite brow"
        phone.pill.textField.sendActions(for: .editingChanged)

        // On its side (the Duo's inner display turned, an iPhone rotated): the tab bar layout.
        resize(to: CGSize(width: 951, height: 669))
        await spin(0.5)
        XCTAssertTrue(browser.chrome is PadChrome, "wide window: the tab bar layout")
        XCTAssertEqual(store.visibleTabs.map(\.id), ids, "same tabs, same order")
        XCTAssertEqual(store.selected?.id, selected)
        let field = try XCTUnwrap(focusedField(in: browser.view), "the address stays focused")
        XCTAssertEqual(field.text, "kite brow", "with what was typed")
        XCTAssertFalse(browser.view.subviews.contains { $0 === phone.view }, "the old chrome is gone")

        // And back: one phone chrome again, the insets its own.
        resize(to: CGSize(width: 466, height: 678))
        await spin(0.5)
        XCTAssertTrue(browser.chrome is PhoneChrome)
        XCTAssertEqual(browser.children.filter { $0 is PhoneChrome || $0 is PadChrome }.count, 1)
        XCTAssertGreaterThan(browser.additionalSafeAreaInsets.bottom, 0, "the page clears the bottom bar")
        XCTAssertEqual(browser.additionalSafeAreaInsets.top, 0)
    }

    /// Unfolding (or turning the phone) while a tab swipe is under the finger: the tab bar
    /// layout takes over once (no chrome swap inside a swap), and the page is left square and
    /// in place, without the neighbour's snapshot.
    func testSwitchDuringATabSwipe() async throws {
        let store = TabStore(sceneIdentifier: "phone-chrome-\(UUID().uuidString)")
        let browser = BrowserViewController(store: store)
        self.browser = browser
        try host(browser, size: CGSize(width: 466, height: 678))
        store.open(URL(string: "about:blank#one"))
        store.open(URL(string: "about:blank#two"), select: false)
        await spin(0.3)
        let phone = try XCTUnwrap(browser.chrome as? PhoneChrome)
        let before = Set(browser.view.subviews.map(ObjectIdentifier.init))
        phone.swipe.begin()
        phone.swipe.update(translation: -120)
        XCTAssertNotEqual(browser.pageContainer.transform, .identity)

        resize(to: CGSize(width: 951, height: 669))
        await spin(0.5)
        XCTAssertTrue(browser.chrome is PadChrome)
        XCTAssertEqual(browser.children.filter { $0 is PhoneChrome || $0 is PadChrome }.count, 1)
        XCTAssertEqual(browser.pageContainer.transform, .identity)
        XCTAssertEqual(browser.pageContainer.layer.cornerRadius, 0)
        XCTAssertFalse(phone.swipe.isActive)
        let leftovers = browser.view.subviews.filter { !before.contains(ObjectIdentifier($0)) && !($0 === browser.chrome?.view) }
        XCTAssertTrue(leftovers.isEmpty, "the neighbour's snapshot stays behind: \(leftovers)")
    }

    /// A fold while typing in a sheet or an alert (History search, the sign-in prompt): the
    /// field loses the focus as the keyboard goes, before or after the resize, and gets it
    /// back with its text. Without a fold, a field that lost the focus stays without it.
    func testFoldKeepsTheFocusInASheetAndAnAlert() async throws {
        let store = TabStore(sceneIdentifier: "phone-chrome-\(UUID().uuidString)")
        let browser = BrowserViewController(store: store)
        self.browser = browser
        try host(browser, size: CGSize(width: 466, height: 678))
        await spin(0.3)

        let sheet = UIViewController()
        let field = UITextField(frame: CGRect(x: 20, y: 80, width: 200, height: 44))
        sheet.view.addSubview(field)
        browser.presentOnTop(UINavigationController(rootViewController: sheet), animated: false)
        await spin(0.3)
        XCTAssertTrue(field.becomeFirstResponder())
        field.text = "hacker"

        // The keyboard goes after the window moved (unfolding).
        resize(to: CGSize(width: 951, height: 669))
        field.resignFirstResponder()
        await spin(FoldFocus.settle + 0.3)
        XCTAssertTrue(field.isFirstResponder, "the focus comes back after unfolding")
        XCTAssertEqual(field.text, "hacker")

        // The keyboard goes first (folding).
        field.resignFirstResponder()
        resize(to: CGSize(width: 466, height: 678))
        await spin(FoldFocus.settle + 0.3)
        XCTAssertTrue(field.isFirstResponder, "the focus comes back after folding")

        // No fold: closing the keyboard keeps it closed.
        await spin(FoldFocus.interval)
        field.resignFirstResponder()
        await spin(FoldFocus.settle + 0.3)
        XCTAssertFalse(field.isFirstResponder)

        // The sign-in prompt (an alert over the sheet).
        let alert = UIAlertController(title: "Log In", message: nil, preferredStyle: .alert)
        alert.addTextField { $0.placeholder = "User Name" }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        browser.presentOnTop(alert, animated: false)
        await spin(0.5)
        let user = try XCTUnwrap(alert.textFields?.first)
        if !user.isFirstResponder { XCTAssertTrue(user.becomeFirstResponder()) }
        user.text = "ada"
        resize(to: CGSize(width: 951, height: 669))
        user.resignFirstResponder()
        await spin(FoldFocus.settle + 0.3)
        XCTAssertTrue(user.isFirstResponder, "the prompt keeps its focus across a fold")
        XCTAssertEqual(user.text, "ada")
        alert.dismiss(animated: false)
        sheet.dismiss(animated: false)
        await spin(0.2)
    }

    private func focusedField(in view: UIView) -> UITextField? {
        if let field = view as? UITextField, field.isFirstResponder { return field }
        for subview in view.subviews { if let found = focusedField(in: subview) { return found } }
        return nil
    }

    func testInlineCompletionKeepsWhatStillMatches() {
        let pill = PhoneAddressPill(frame: CGRect(x: 0, y: 0, width: 300, height: 48))
        XCTAssertEqual(pill.completedText, "", "nothing typed, nothing completed")
        XCTAssertEqual(PhoneAddressPill.completion(for: "wi", url: URL(string: "https://www.wikipedia.org/")!), "kipedia.org")
    }
}
