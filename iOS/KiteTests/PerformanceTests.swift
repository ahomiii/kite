import XCTest
import WebKit
@testable import Kite

/// Which WebKit SPI the performance work relies on exists in the iOS WebKit the app runs
/// on (private headers are not in the SDK; the Mac app checks the same with
/// scripts/bench-spi.sh), and that the pieces built on it behave.
@MainActor
final class PerfSPITests: XCTestCase {
    private func has(_ cls: AnyClass?, _ name: String) -> Bool {
        guard let cls else { return false }
        return class_getInstanceMethod(cls, NSSelectorFromString(name)) != nil
    }

    private func hasClassMethod(_ cls: AnyClass?, _ name: String) -> Bool {
        guard let cls else { return false }
        return class_getClassMethod(cls, NSSelectorFromString(name)) != nil
    }

    func testSPIInventory() {
        let symbol = { (name: String) in dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) != nil }
        // Used by Kite on iOS: must exist.
        let required: [(String, Bool)] = [
            ("WKContextSetCacheModel (C)", symbol("WKContextSetCacheModel")),
            ("-[WKWebView _preconnectToServer:]", has(WKWebView.self, "_preconnectToServer:")),
            ("-[WKWebView _clearBackForwardCache]", has(WKWebView.self, "_clearBackForwardCache")),
            ("-[WKBackForwardList _clear]", has(WKBackForwardList.self, "_clear")),
            ("-[WKWebView _setObservedRenderingProgressEvents:]", has(WKWebView.self, "_setObservedRenderingProgressEvents:")),
            ("-[WKWebView _doAfterNextPresentationUpdate:]", has(WKWebView.self, "_doAfterNextPresentationUpdate:")),
            ("-[WKWebView _webProcessIdentifier]", has(WKWebView.self, "_webProcessIdentifier")),
            ("-[WKWebView _isPlayingAudio]", has(WKWebView.self, "_isPlayingAudio")),
            ("+[WKPreferences _features]", hasClassMethod(WKPreferences.self, "_features")),
            ("-[WKPreferences _setEnabled:forFeature:]", has(WKPreferences.self, "_setEnabled:forFeature:")),
        ]
        // Looked at; used only where present.
        let optional: [(String, Bool)] = [
            ("WKContextGetCacheModel (C)", symbol("WKContextGetCacheModel")),
            ("-[WKWebViewConfiguration _setWaitsForPaintAfterViewDidMoveToWindow:]",
             has(WKWebViewConfiguration.self, "_setWaitsForPaintAfterViewDidMoveToWindow:")),
            ("-[WKWebView _killWebContentProcess]", has(WKWebView.self, "_killWebContentProcess")),
            ("-[WKWebView _processWillSuspendForTesting:] (measured, not used)", has(WKWebView.self, "_processWillSuspendForTesting:")),
            ("-[WKWebView _gpuProcessIdentifier]", has(WKWebView.self, "_gpuProcessIdentifier")),
            ("-[WKWebsiteDataStore _networkProcessIdentifier]", has(WKWebsiteDataStore.self, "_networkProcessIdentifier")),
            ("+[WKProcessPool _webContentProcessInfo]", hasClassMethod(WKProcessPool.self, "_webContentProcessInfo")),
            ("-[WKProcessPool _warmInitialProcess]", has(WKProcessPool.self, "_warmInitialProcess")),
            ("-[WKWebView _close]", has(WKWebView.self, "_close")),
            ("-[WKPreferences _setHiddenPageDOMTimerThrottlingEnabled:]", has(WKPreferences.self, "_setHiddenPageDOMTimerThrottlingEnabled:")),
            ("feature PreferPageRenderingUpdatesNear60FPSEnabled", WebFeatureFlags.features["PreferPageRenderingUpdatesNear60FPSEnabled"] != nil),
            ("feature SpeculationRulesPrefetchEnabled", WebFeatureFlags.features["SpeculationRulesPrefetchEnabled"] != nil),
            ("-[WKWebpagePreferences _setNetworkConnectionIntegrityPolicy:]", has(WKWebpagePreferences.self, "_setNetworkConnectionIntegrityPolicy:")),
            ("-[WKWebView _allMediaPresentationsClosed]", has(WKWebView.self, "_allMediaPresentationsClosed")),
            ("-[WKWebView _isClosed]", has(WKWebView.self, "_isClosed")),
        ]
        for (name, present) in required + optional { print("KITE_SPI \(present ? "YES" : "no ") \(name)") }
        for (name, present) in required { XCTAssertTrue(present, "\(name) is missing from this WebKit") }
    }

    func testWebBrowserCacheModel() {
        _ = WebEngine.shared.makeConfiguration(isPrivate: false)
        XCTAssertEqual(WebEngine.shared.cacheModel, 2, "kWKCacheModelPrimaryWebBrowser")
    }

    func testPagesRenderAtDisplayRate() throws {
        let configuration = WebEngine.shared.makeConfiguration(isPrivate: false)
        let on = WebFeatureFlags.isEnabled("PreferPageRenderingUpdatesNear60FPSEnabled", in: configuration.preferences)
        try XCTSkipIf(on == nil, "this WebKit has no near-60-fps flag")
        XCTAssertEqual(on, false)
    }
}

/// Tabs, web views and their lifecycle (real WKWebViews with data: pages).
@MainActor
final class TabLifecycleTests: XCTestCase {
    static func page(_ text: String) -> URL {
        URL(string: "data:text/html," + "<title>\(text)</title><h1>\(text)</h1>".addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)!
    }

    func waitUntil(_ timeout: TimeInterval = 10, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    func makeStore() -> TabStore {
        let store = TabStore(sceneIdentifier: "test-\(UUID().uuidString)")
        TabLifecycle.shared.register(store)
        return store
    }

    func testSpareBackItemIsRemoved() {
        let webView = KiteWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), configuration: WebEngine.shared.makeConfiguration(isPrivate: false))
        webView.load(URLRequest(url: URL(string: "about:blank")!))
        waitUntil { !webView.isLoading && webView.url != nil }
        webView.load(URLRequest(url: Self.page("one")))
        waitUntil { webView.canGoBack }
        XCTAssertTrue(webView.canGoBack, "about:blank left a back item")
        WebKitPrivate.clearBackForwardList(webView)
        waitUntil { !webView.canGoBack }
        XCTAssertFalse(webView.canGoBack)
        XCTAssertEqual(webView.backForwardList.backList.count, 0)
    }

    func testTimerOnlyWhileSomethingIsDue() {
        let store = makeStore()
        let first = store.open(Self.page("a"))
        first.ensureWebView()
        waitUntil { first.webView?.isLoading == false }
        let second = store.open(Self.page("b"))   // selected: the first is hidden now
        second.ensureWebView()
        waitUntil { second.webView?.isLoading == false }
        TabLifecycle.shared.reschedule()
        XCTAssertTrue(TabLifecycle.shared.hasTimerForBench, "a hidden live tab has a back/forward cache trim and a sleep due")
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertFalse(TabLifecycle.shared.hasTimerForBench, "no timer in the background")
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertTrue(TabLifecycle.shared.hasTimerForBench)
        first.sleep()
        second.sleep()
        store.closeAll(isPrivate: false)
        TabLifecycle.shared.reschedule()
    }

    /// A warning sleeps one hidden tab, the least recently used of those unused for 5 minutes;
    /// never one just left, never the tab on screen (TabUnloadingTests has the rest of the policy).
    func testMemoryWarningSleepsOneHiddenTab() {
        let store = makeStore()
        let older = store.open(Self.page("older"))
        older.ensureWebView()
        let old = store.open(Self.page("old"))
        old.ensureWebView()
        let recent = store.open(Self.page("recent"))
        recent.ensureWebView()
        let front = store.open(Self.page("front"))
        front.ensureWebView()
        waitUntil { [older, old, recent, front].allSatisfy { $0.webView?.isLoading == false } }
        TabLifecycle.shared.setHiddenForTesting(older, secondsAgo: 900)
        TabLifecycle.shared.setHiddenForTesting(old, secondsAgo: 600)
        TabLifecycle.shared.setHiddenForTesting(recent, secondsAgo: 30)
        TabLifecycle.shared.resetWarningForTesting()
        TabLifecycle.shared.handleMemoryWarning()
        XCTAssertFalse(older.hasWebView, "the least recently used hidden tab sleeps")
        XCTAssertNotNil(older.interactionState, "…keeping its back list")
        XCTAssertTrue(old.hasWebView, "one tab per warning")
        TabLifecycle.shared.handleMemoryWarning()
        XCTAssertTrue(old.hasWebView, "UIKit's warning and the pressure source's are one event")
        TabLifecycle.shared.resetWarningForTesting()
        TabLifecycle.shared.handleMemoryWarning()
        XCTAssertFalse(old.hasWebView, "the next warning: the next tab")
        TabLifecycle.shared.resetWarningForTesting()
        TabLifecycle.shared.handleMemoryWarning()
        XCTAssertTrue(recent.hasWebView, "never a tab left a moment ago")
        XCTAssertTrue(front.hasWebView, "never the tab on screen")
        TabLifecycle.shared.resetWarningForTesting()
        for tab in [recent, front] { tab.sleep() }
        store.closeAll(isPrivate: false)
    }

    func testHiddenTabWhoseProcessEndedBecomesARecord() throws {
        let store = makeStore()
        let hidden = store.open(Self.page("crash"))
        let webView = hidden.ensureWebView()
        waitUntil { !webView.isLoading }
        let front = store.open(Self.page("front"))
        front.ensureWebView()
        let kill = NSSelectorFromString("_killWebContentProcess")
        try XCTSkipUnless(webView.responds(to: kill), "no _killWebContentProcess")
        webView.perform(kill)
        waitUntil(4) { !hidden.hasWebView }
        if hidden.hasWebView {
            // Some simulator runtimes refuse the kill ("Client not entitled",
            // com.apple.runningboard.terminateprocess): report the end as WebKit would.
            webView.navigationDelegate?.webViewWebContentProcessDidTerminate?(webView)
        }
        XCTAssertFalse(hidden.hasWebView)
        XCTAssertNotNil(hidden.interactionState, "keeps its back list to reload where it was")
        front.sleep()
        store.closeAll(isPrivate: false)
    }

    func testPreconnectOncePerOrigin() throws {
        let webView = KiteWebView(frame: .zero, configuration: WebEngine.shared.makeConfiguration(isPrivate: false))
        try XCTSkipUnless(webView.responds(to: NSSelectorFromString("_preconnectToServer:")))
        try XCTSkipIf(ProcessInfo.processInfo.isLowPowerModeEnabled)
        Preconnect.resetForTesting()
        Preconnect.hint(URL(string: "https://example.com/a")!, webView: webView)
        Preconnect.hint(URL(string: "https://example.com/b?c")!, webView: webView)
        Preconnect.hint(URL(string: "https://www.example.org/")!, webView: webView)
        Preconnect.hint(URL(string: "kite://settings")!, webView: webView)
        XCTAssertEqual(Preconnect.count, 2)
    }
}

@MainActor
final class SnapshotStoreTests: XCTestCase {
    func image(width: CGFloat, height: CGFloat, scale: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
        }
    }

    func testSnapshotsAreSmallAndSurviveTheCache() throws {
        let tab = Tab(url: URL(string: "https://example.com")!, isPrivate: false)
        tab.snapshot = image(width: 440, height: 956, scale: 3)   // what an iPhone took before
        let stored = try XCTUnwrap(tab.snapshot)
        XCTAssertLessThanOrEqual(stored.size.width * stored.scale, SnapshotStore.maxPixelWidth + 1)
        // On disk (JPEG), read back once the decoded copy is dropped.
        let file = SnapshotStore.directory.appendingPathComponent(tab.id.uuidString + ".jpg")
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: file.path) && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        let bytes = try XCTUnwrap(try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)
        XCTAssertLessThan(bytes, 200_000)
        SnapshotStore.shared.trimMemory()
        XCTAssertNotNil(tab.snapshot)
        SnapshotStore.shared.remove(tab.id)
        XCTAssertNil(tab.snapshot)
    }

    /// Leaving the screen takes a snapshot and drops the decoded cache at once: the snapshot
    /// stays readable while its file is written, and the tab isn't marked as having none.
    func testSnapshotReadableWhileItsFileIsWritten() throws {
        let tab = Tab(url: URL(string: "https://example.com/race")!, isPrivate: false)
        tab.snapshot = image(width: 240, height: 520, scale: 3)
        SnapshotStore.shared.trimMemory()
        XCTAssertNotNil(tab.snapshot, "readable before its file is written")
        let file = SnapshotStore.directory.appendingPathComponent(tab.id.uuidString + ".jpg")
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: file.path) && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(file.path.contains("/Caches/"), "kept where iOS doesn't purge it")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        SnapshotStore.shared.trimMemory()
        XCTAssertNotNil(tab.snapshot, "read back from disk")
        SnapshotStore.shared.remove(tab.id)
        XCTAssertNil(tab.snapshot)
    }

    func testPrivateSnapshotsNeverTouchDisk() {
        let tab = Tab(url: URL(string: "https://example.com")!, isPrivate: true)
        tab.snapshot = image(width: 300, height: 600, scale: 2)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertFalse(FileManager.default.fileExists(atPath: SnapshotStore.directory.appendingPathComponent(tab.id.uuidString + ".jpg").path))
        SnapshotStore.shared.trimMemory()
        XCTAssertNotNil(tab.snapshot, "kept compressed in memory")
        SnapshotStore.shared.remove(tab.id)
    }

    func testSnapshotWidth() {
        XCTAssertEqual(TabSnapshots.snapshotWidth(for: 402, scale: 3), 240)
        XCTAssertEqual(TabSnapshots.snapshotWidth(for: 1194, scale: 2), 360)
        XCTAssertEqual(TabSnapshots.snapshotWidth(for: 200, scale: 2), 200)
    }
}
