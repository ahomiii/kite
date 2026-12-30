import XCTest
@testable import Kite

/// Bugs fixed in the lock over private tabs: who has the keyboard while they are locked, and
/// what is left of the cover afterwards. In the app's own window (the lock covers scenes).
@MainActor
final class RegressionPrivateLockTests: XCTestCase {
    private var browser: BrowserViewController!
    private var tab: Tab!

    override func setUp() async throws {
        UserDefaults.standard.set("succeed", forKey: "KitePrivateLockAuth")
        browser = try await TestBrowser.browser()
        browser.view.window?.makeKeyAndVisible()
        tab = browser.store.open(nil, isPrivate: true, select: true)
        XCTAssertFalse(PrivateLock.shared.isLocked)
    }

    override func tearDown() async throws {
        browser.store.closeAll(isPrivate: true, includingPinned: true)
        if browser.store.isPrivate { browser.store.setPrivate(false) }
        PrivateLock.shared.refreshAll(animated: false)
        for case let cover as PrivateLockWindow in browser.view.window?.windowScene?.windows ?? [] { cover.isHidden = true }
        browser.view.window?.makeKey()
        UserDefaults.standard.removeObject(forKey: "KitePrivateLockAuth")
    }

    private var cover: PrivateLockWindow? {
        browser.view.window?.windowScene?.windows.compactMap { $0 as? PrivateLockWindow }.first { !$0.isHidden }
    }

    private func unlock() async -> Bool {
        await withCheckedContinuation { done in PrivateLock.shared.unlock { done.resume(returning: $0) } }
    }

    /// A hardware keyboard's shortcuts and typing reached the private page under the lock.
    func testTheLockTakesTheKeyboard() throws {
        XCTAssertEqual(browser.view.window?.isKeyWindow, true)
        PrivateLock.shared.lockIfNeeded()
        let cover = try XCTUnwrap(cover)
        XCTAssertTrue(cover.isKeyWindow)
        XCTAssertEqual(browser.view.window?.isKeyWindow, false)
    }

    /// What was being typed went on being edited behind the lock.
    func testLockingEndsEditing() async throws {
        browser.chrome?.focusAddressBar()
        let window = try XCTUnwrap(browser.view.window)
        let editing = await TestBrowser.wait(timeout: 8) { FoldFocus.focusedTextInput(in: window) != nil }
        XCTAssertTrue(editing, "the address is being typed")
        PrivateLock.shared.lockIfNeeded()
        XCTAssertNil(FoldFocus.focusedTextInput(in: window))
    }

    /// Unlocked, no window of the browser had the keyboard any more.
    func testUnlockingGivesTheKeyboardBack() async throws {
        let window = try XCTUnwrap(browser.view.window)
        PrivateLock.shared.lockIfNeeded()
        XCTAssertFalse(window.isKeyWindow)
        let unlocked = await unlock()
        XCTAssertTrue(unlocked)
        XCTAssertTrue(window.isKeyWindow, "at once, while the cover still fades")
        let gone = await TestBrowser.wait(timeout: 8) { self.cover == nil }
        XCTAssertTrue(gone)
        XCTAssertTrue(window.isKeyWindow)
    }

    /// The cover of a closed window stayed behind.
    func testAClosedWindowsCoverGoesWithIt() throws {
        PrivateLock.shared.lockIfNeeded()
        let cover = try XCTUnwrap(cover)
        let scene = try XCTUnwrap(browser.view.window?.windowScene)
        NotificationCenter.default.post(name: UIScene.didDisconnectNotification, object: scene)
        XCTAssertTrue(cover.isHidden)
        XCTAssertNil(self.cover)
    }
}
