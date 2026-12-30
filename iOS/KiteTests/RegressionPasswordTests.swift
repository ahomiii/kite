import LocalAuthentication
import WebKit
import XCTest
@testable import Kite

/// Bugs fixed in filling and saving passwords, in the AutoFill bar and in the save banner.
/// Fake logins in the test run's in-memory store; no keychain.
@MainActor
final class RegressionPasswordTests: RegressionWindowTestCase {
    private var store: PasswordStore { .shared }

    override func setUp() async throws {
        try await super.setUp()
        XCTAssertTrue(store.isMemory)
    }

    override func tearDown() async throws {
        for login in store.logins where login.origin.host.hasSuffix("regression.example") {
            await withCheckedContinuation { done in store.delete(login) { _ in done.resume() } }
        }
        try await super.tearDown()
    }

    private static let form = """
    <form action="/session"><input id="u" type="email" autocomplete="username">
    <input id="p" type="password" autocomplete="PASSWORD"><button type="submit">Go</button></form>
    <script>document.forms[0].addEventListener('submit', e => e.preventDefault())</script>
    """

    private func save(_ user: String, _ password: String, host: String) async throws -> Login {
        let login = Login(origin: try XCTUnwrap(SiteOrigin(string: "https://\(host)")), username: user)
        await withCheckedContinuation { done in store.save([(login, password)]) { _ in done.resume() } }
        return login
    }

    private func password(_ login: Login) async -> String? {
        await withCheckedContinuation { done in store.password(for: login) { done.resume(returning: $0) } }
    }

    /// What the page script sends (in Kite's world, from the page's own frame).
    private func send(_ message: [String: Any], from tab: Tab) async throws {
        _ = try await tab.webView?.callAsyncJavaScript("return await webkit.messageHandlers.kitePasswords.postMessage(m) ?? 0",
                                                       arguments: ["m": message], contentWorld: PasswordManager.world)
    }

    /// The first button of the bar over the keyboard.
    private func tapBar(in browser: BrowserViewController) throws {
        let bar = try XCTUnwrap(Look.find("autofillBar", in: browser.view), "the AutoFill bar")
        try XCTUnwrap(Look.views(UIButton.self, in: bar).first).sendActions(for: .primaryActionTriggered)
    }

    private func bannerTitle(in browser: BrowserViewController, within timeout: TimeInterval = 2) async -> String? {
        await TestBrowser.wait(timeout: timeout) { Look.find("savePasswordBanner", in: browser.view) != nil }
        return Look.find("savePasswordBanner", in: browser.view).flatMap { Look.views(UILabel.self, in: $0).compactMap(\.text).first { $0.contains("Password") } }
    }

    private final class FrameCatcher: NSObject, WKScriptMessageHandler {
        var frame: WKFrameInfo?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { frame = message.frameInfo }
    }

    private func context(_ tab: Tab) async throws -> PasswordManager.FrameContext {
        let webView = try XCTUnwrap(tab.webView)
        let catcher = FrameCatcher()
        webView.configuration.userContentController.add(catcher, contentWorld: PasswordManager.world, name: "frameCatcher")
        _ = try await webView.callAsyncJavaScript("webkit.messageHandlers.frameCatcher.postMessage(1); return 1", contentWorld: PasswordManager.world)
        await TestBrowser.wait(timeout: 8) { catcher.frame != nil }
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "frameCatcher", contentWorld: PasswordManager.world)
        let frame = try XCTUnwrap(catcher.frame)
        return PasswordManager.FrameContext(webView: webView, frame: frame, origin: try XCTUnwrap(SiteOrigin(frame.securityOrigin)))
    }

    /// On a site opened in spite of its bad certificate, passwords were filled and saved.
    func testNoPasswordsOnASiteWithABypassedCertificate() async throws {
        let browser = try makeBrowser()
        let page = Self.form.replacingOccurrences(of: "PASSWORD", with: "current-password")
        let good = await show(page, as: "https://good.regression.example/", in: browser)
        let trusted = try await context(good)
        XCTAssertTrue(trusted.canFill)
        XCTAssertTrue(trusted.canSave)

        let bad = await show(page, as: "https://bad.regression.example/", in: browser)
        CertificateExceptions.allow(host: "bad.regression.example", fingerprint: Data([1, 2, 3]), isPrivate: false)
        let bypassed = try await context(bad)
        XCTAssertFalse(bypassed.canFill)
        XCTAssertFalse(bypassed.canSave)
        // And end to end: a sent form offers nothing.
        try await send(["t": "submit", "u": "ada", "p": "secret-1", "old": "", "n": false], from: bad)
        _ = await TestBrowser.js(bad, "location.hash = 'in'; return 1")
        let title = await bannerTitle(in: browser, within: 0.6)
        XCTAssertNil(title)
    }

    /// A suggested strong password for an account that is already saved replaced the saved one
    /// without asking (and Undo could not bring it back).
    func testAStrongPasswordForASavedAccountAsksToUpdate() async throws {
        let browser = try makeBrowser()
        let login = try await save("ada", "old-password", host: "change.regression.example")
        let tab = await show(Self.form.replacingOccurrences(of: "PASSWORD", with: "new-password"), as: "https://change.regression.example/", in: browser)
        try await send(["t": "focus", "k": "new", "r": [0, 0, 100, 20]], from: tab)
        try tapBar(in: browser)
        let suggested = await TestBrowser.wait(timeout: 8) { await TestBrowser.js(tab, "return p.value.length") == "20" }
        XCTAssertTrue(suggested, "the strong password is in the field")
        let strong = await TestBrowser.js(tab, "return p.value")
        try await send(["t": "submit", "u": "ada", "p": strong, "old": "", "n": true], from: tab)
        _ = await TestBrowser.js(tab, "location.hash = 'done'; return 1")
        let title = await bannerTitle(in: browser)
        XCTAssertEqual(title, "Update Password?")
        let kept = await password(login)
        XCTAssertEqual(kept, "old-password", "nothing changes before Update")
    }

    /// Filling a login the user picked asked for Face ID, every time.
    func testFillingNeverAsksForFaceID() async throws {
        let browser = try makeBrowser()
        _ = try await save("ada", "fill-me", host: "fill.regression.example")
        let tab = await show(Self.form.replacingOccurrences(of: "PASSWORD", with: "current-password"), as: "https://fill.regression.example/", in: browser)
        // As with the keychain's store, where asking reaches the system: counted, and agreed to.
        let stubs = MethodStubs()
        var asked = 0
        let canAsk: @convention(block) (LAContext, Int, UnsafeMutableRawPointer?) -> Bool = { _, _, _ in true }
        let ask: @convention(block) (LAContext, Int, NSString, @escaping @convention(block) (Bool, NSError?) -> Void) -> Void = { _, _, _, reply in
            asked += 1
            reply(true, nil)
        }
        try stubs.replace(LAContext.self, "canEvaluatePolicy:error:", with: canAsk)
        try stubs.replace(LAContext.self, "evaluatePolicy:localizedReason:reply:", with: ask)
        try Look.store(false, in: "isMemory", of: store)
        defer {
            stubs.restore()
            try? Look.store(true, in: "isMemory", of: store)
        }
        for _ in 0..<2 {
            PasswordAuth.lock()   // no grace left from an earlier answer
            _ = await TestBrowser.js(tab, "p.value = ''; u.value = ''; return 1")
            try await send(["t": "focus", "k": "current", "r": [0, 0, 100, 20]], from: tab)
            try tapBar(in: browser)
            let filled = await TestBrowser.wait(timeout: 8) { await TestBrowser.js(tab, "return u.value + ' ' + p.value") == "ada fill-me" }
            XCTAssertTrue(filled)
        }
        XCTAssertEqual(asked, 0)
        var shown = false
        PasswordAuth.authenticate("Show the password") { shown = $0 }   // what does ask, would be counted
        let answered = await TestBrowser.wait(timeout: 1) { shown }
        XCTAssertTrue(answered)
        XCTAssertEqual(asked, 1)
    }

    /// The AutoFill bar lay under the Duo's sensor column, beside the keyboard.
    func testTheAutofillBarClearsASideColumn() throws {
        let controller = UIViewController()
        try host(controller, size: CGSize(width: 466, height: 678))
        let bar = AutofillBar(items: [.generate("aaaaaa-bbbbbb-cccccc")], site: "page.example", webView: WKWebView()) { _ in }
        controller.view.addSubview(bar)
        for (left, right) in [(CGFloat(0), CGFloat(84)), (84, 0)] {
            controller.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: left, bottom: 0, right: right)
            controller.view.layoutIfNeeded()
            bar.reposition(animated: false)
            XCTAssertGreaterThanOrEqual(bar.frame.minX, left)
            XCTAssertLessThanOrEqual(bar.frame.maxX, 466 - right)
            XCTAssertGreaterThan(bar.frame.width, 300, "and still uses the room there is")
        }
    }

    /// The save banner took the colours of the page under it and washed out over light ones.
    func testTheSaveBannerHasItsOwnSurface() throws {
        let browser = try makeBrowser()
        let banner = SaveBanner(symbol: "key.fill", title: "Save Password?", detail: "ada", actions: [.init("Save", .filled) {}])
        browser.view.addSubview(banner)
        banner.reposition()
        banner.layoutIfNeeded()
        let title = try XCTUnwrap(Look.stored("titleLabel", of: banner, as: UILabel.self))
        let behind = try XCTUnwrap(title.superview?.subviews.prefix { $0 !== title }.first { view in
            view.frame == title.superview?.bounds
                && [.light, .dark].allSatisfy { view.backgroundColor?.resolvedColor(with: UITraitCollection(userInterfaceStyle: $0)).cgColor.alpha ?? 0 >= 0.8 }
        }, "a nearly opaque surface under the text")
        XCTAssertFalse(behind.isHidden)
        XCTAssertEqual(behind.alpha, 1)
    }
}
