import XCTest
import WebKit
@testable import Kite

/// The tab unloading policy (the Mac's, TabLifecycle.protection): protections, one tab at a time
/// under pressure, a critical episode, "Never", explicit page close, and what a slept tab brings back.
@MainActor
final class TabUnloadingTests: XCTestCase {
    private var stores: [TabStore] = []

    override func tearDown() async throws {
        TabLifecycle.pressureLevelOverride = nil
        TabLifecycle.shared.resetWarningForTesting()
        Preferences.shared.defaults.removeObject(forKey: Preferences.Key.tabSleepMinutes)
        for store in stores {
            for tab in store.allTabs { tab.sleep() }
            store.closeAll(isPrivate: false)
        }
        stores = []
    }

    private func page(_ text: String) -> URL { TabLifecycleTests.page(text) }

    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    /// A store with `count` live hidden tabs (hidden `minutes` ago each, oldest first) and a tab on screen.
    private func hiddenTabs(_ minutes: [Double]) -> (hidden: [Tab], front: Tab) {
        let store = TabStore(sceneIdentifier: "unload-\(UUID().uuidString)")
        TabLifecycle.shared.register(store)
        stores.append(store)
        let hidden = minutes.indices.map { index -> Tab in
            let tab = store.open(page("tab\(index)"))
            tab.ensureWebView()
            return tab
        }
        let front = store.open(page("front"))
        front.ensureWebView()
        waitUntil { (hidden + [front]).allSatisfy { $0.webView?.isLoading == false } }
        for (tab, ago) in zip(hidden, minutes) { TabLifecycle.shared.setHiddenForTesting(tab, secondsAgo: ago * 60) }
        TabLifecycle.shared.resetWarningForTesting()
        return (hidden, front)
    }

    func testPrivateSessionAcrossWindows() {
        let a = TabStore(sceneIdentifier: UUID().uuidString), b = TabStore(sceneIdentifier: UUID().uuidString)
        stores += [a, b]
        for store in [a, b] { TabLifecycle.shared.register(store) }
        let first = a.open(nil, isPrivate: true), second = b.open(nil, isPrivate: true)
        let shared = WebEngine.shared.dataStore(isPrivate: true)
        HTTPSFirst.noteTLS(host: "private.example", isPrivate: true)
        a.close(first)
        XCTAssertTrue(HTTPSFirst.hasAnsweredTLS("private.example", isPrivate: true))
        XCTAssertTrue(WebEngine.shared.dataStore(isPrivate: true) === shared)
        b.close(second)
        XCTAssertFalse(HTTPSFirst.hasAnsweredTLS("private.example", isPrivate: true))
        XCTAssertFalse(WebEngine.shared.dataStore(isPrivate: true) === shared)
    }

    func testProtections() {
        let (tabs, front) = hiddenTabs([10, 10, 10, 10, 10])
        let lifecycle = TabLifecycle.shared
        XCTAssertEqual(lifecycle.protection(of: front), .hard, "on screen")
        XCTAssertEqual(lifecycle.protection(of: tabs[0]), .none)
        tabs[0].hadUserEdits = true
        XCTAssertEqual(lifecycle.protection(of: tabs[0]), .soft, "typed into")
        tabs[1].setShowsPDFForTesting(true)
        XCTAssertEqual(lifecycle.protection(of: tabs[1]), .soft, "a PDF")
        tabs[2].setAudibleEndedForTesting(secondsAgo: 20)
        XCTAssertEqual(lifecycle.protection(of: tabs[2]), .soft, "heard 20 s ago")
        tabs[2].setAudibleEndedForTesting(secondsAgo: 90)
        XCTAssertEqual(lifecycle.protection(of: tabs[2]), .none, "heard 90 s ago")
        tabs[3].isInPictureInPicture = true
        XCTAssertEqual(lifecycle.protection(of: tabs[3]), .hard, "picture in picture")
        XCTAssertFalse(TabLifecycle.canSleepOffScreen(tabs[3]), "not even when its tab group leaves the screen")
        tabs[3].isInPictureInPicture = false
        tabs[4].setLoadStartedForTesting(secondsAgo: 5)
        XCTAssertEqual(lifecycle.protection(of: tabs[4]), .none, "not loading any more")
    }

    func testSoftProtectedTabsGoLastUnderPressure() {
        let (tabs, _) = hiddenTabs([30, 20, 10])
        tabs[0].hadUserEdits = true   // the oldest, but typed into
        XCTAssertEqual(TabLifecycle.shared.pressureCandidates().filter { tabs.contains($0) }, [tabs[1], tabs[2], tabs[0]])
        TabLifecycle.shared.handleMemoryWarning()
        XCTAssertTrue(tabs[0].hasWebView, "the typed-into tab is kept while others can go")
        XCTAssertFalse(tabs[1].hasWebView)
        XCTAssertTrue(tabs[2].hasWebView)
    }

    func testProactiveSleepSkipsProtectedTabs() {
        Preferences.shared.tabSleepMinutes = 5
        let (tabs, _) = hiddenTabs([10, 10])
        tabs[0].hadUserEdits = true
        TabLifecycle.shared.sweep()
        XCTAssertTrue(tabs[0].hasWebView, "typed text is never lost to the clock")
        XCTAssertFalse(tabs[1].hasWebView)
        TabLifecycle.shared.reschedule()
        XCTAssertTrue(TabLifecycle.shared.hasTimerForBench, "the protected tab is looked at again later")
    }

    func testCriticalPressureOneTabAtATime() {
        let (tabs, front) = hiddenTabs([40, 30, 20, 10])
        TabLifecycle.pressureLevelOverride = 4
        TabLifecycle.shared.handleMemoryWarning(critical: true)
        XCTAssertTrue(TabLifecycle.shared.criticalReliefActive)
        XCTAssertEqual(tabs.map(\.hasWebView), [false, true, true, true], "one tab at once")
        XCTAssertEqual(TabLifecycle.shared.criticalEpisodeCap, 2, "at most half of the hidden tabs")
        TabLifecycle.shared.criticalReliefTick()
        XCTAssertEqual(tabs.map(\.hasWebView), [false, false, true, true], "one more per step")
        TabLifecycle.shared.criticalReliefTick()
        XCTAssertEqual(tabs.map(\.hasWebView), [false, false, true, true], "the cap")
        XCTAssertFalse(TabLifecycle.shared.criticalReliefActive, "the episode ends at the cap")
        XCTAssertTrue(front.hasWebView)
    }

    func testCriticalEpisodeEndsWhenPressureDrops() {
        let (tabs, _) = hiddenTabs([40, 30, 20, 10, 10, 10])
        TabLifecycle.pressureLevelOverride = 4
        TabLifecycle.shared.handleMemoryWarning(critical: true)
        XCTAssertEqual(tabs.filter { !$0.hasWebView }.count, 1)
        TabLifecycle.pressureLevelOverride = 1
        TabLifecycle.shared.criticalReliefTick()
        XCTAssertFalse(TabLifecycle.shared.criticalReliefActive)
        XCTAssertEqual(tabs.filter { !$0.hasWebView }.count, 1, "nothing more once the level is normal")
    }

    func testNeverKeepsEveryTabUnderPressure() {
        Preferences.shared.tabSleepMinutes = 0
        let (tabs, _) = hiddenTabs([40, 30])
        TabLifecycle.pressureLevelOverride = 4
        TabLifecycle.shared.handleMemoryWarning(critical: true)
        XCTAssertTrue(tabs.allSatisfy(\.hasWebView))
        XCTAssertFalse(TabLifecycle.shared.criticalReliefActive)
    }

    func testTypedTextProtectionLastsUntilTheNextPage() {
        let (tabs, _) = hiddenTabs([10])
        let tab = tabs[0]
        tab.hadUserEdits = true
        tab.sleep()
        tab.ensureWebView()   // the page comes back from its record
        waitUntil { tab.webView?.isLoading == false && tab.hadUserEdits }
        XCTAssertTrue(tab.hadUserEdits, "the page a sleep took away is still protected")
        tab.load(page("next"))
        waitUntil { tab.webView?.isLoading == false && !tab.hadUserEdits }
        XCTAssertFalse(tab.hadUserEdits, "a new page: nothing typed yet")
    }

    func testEditMessageMarksTheTab() throws {
        let (tabs, _) = hiddenTabs([10])
        let webView = try XCTUnwrap(tabs[0].webView)
        AutofillManager.pageEdited(webView)
        XCTAssertTrue(tabs[0].hadUserEdits)
        XCTAssertTrue(AutofillScript.loader.contains("t: 'edit'"), "the loader reports trusted typing")
    }

    func testSleepClosesThePage() throws {
        let (tabs, _) = hiddenTabs([10])
        let webView = try XCTUnwrap(tabs[0].webView)   // held: the page must close anyway
        try XCTSkipIf(WebKitPrivate.isClosed(webView) == nil, "no _isClosed")
        tabs[0].sleep()
        waitUntil(3) { WebKitPrivate.isClosed(webView) == true }
        XCTAssertEqual(WebKitPrivate.isClosed(webView), true)
    }

    /// A slept tab comes back where it was: its scroll position and the text in its field
    /// (WebKit's interactionState, saved when the page left the screen).
    func testSleptTabKeepsScrollAndTypedText() async throws {
        let server = try HeaderServer()
        try await server.start()
        defer { server.stop() }
        server.html("/form", """
            <!doctype html><meta name=viewport content="width=device-width"><title>form</title>
            <input id=f name=f><div style="height:6000px"></div>
            """)
        let browser = try await TestBrowser.browser()
        let tab = try await TestBrowser.openTab()
        defer { TestBrowser.close(tab) }
        let loaded = await TestBrowser.load(tab, URL(string: server.base + "/form")!)
        XCTAssertTrue(loaded)
        _ = await TestBrowser.js(tab, "document.getElementById('f').value = 'typed text'; window.scrollTo(0, 1500); return ''")
        await TestBrowser.wait { await TestBrowser.js(tab, "return String(Math.round(scrollY))") == "1500" }
        let other = browser.store.open(nil, select: true)   // the page leaves the screen (WebKit saves its state)
        defer { TestBrowser.close(other) }
        try await Task.sleep(for: .milliseconds(300))
        tab.sleep()
        XCTAssertFalse(tab.hasWebView)
        browser.store.select(tab)   // shown again: a new web view from the record
        await TestBrowser.wait { tab.webView.map { !$0.isLoading && $0.url != nil } ?? false }
        await TestBrowser.wait { await TestBrowser.js(tab, "return document.getElementById('f')?.value ?? ''") == "typed text" }
        let value = await TestBrowser.js(tab, "return document.getElementById('f').value")
        XCTAssertEqual(value, "typed text")
        await TestBrowser.wait { await TestBrowser.js(tab, "return String(Math.round(scrollY))") == "1500" }
        let scroll = await TestBrowser.js(tab, "return String(Math.round(scrollY))")
        XCTAssertEqual(scroll, "1500")
    }
}
