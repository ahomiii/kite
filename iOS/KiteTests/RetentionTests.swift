import WebKit
import XCTest
@testable import Kite

/// Nothing holds a closed tab: its `Tab` and its web view go when the tab is closed (feature
/// hooks, page scripts, snapshots, favicons and the preloader keep no strong reference).
/// The web view's `WKUserContentController` is only measured: with Kite's configuration it
/// outlives the web view (WebKit keeps it; a plain web view's goes at once, the control
/// test). docs/ios-performance.md, round 3.
@MainActor
final class RetentionTests: XCTestCase {
    private final class Weak {
        weak var tab: Tab?
        weak var webView: WKWebView?
        weak var controller: WKUserContentController?
    }

    func testClosedTabsAndTheirWebViewsAreFreed() async throws {
        try await closeTabs(form: false)
    }

    func testClosedTabsWithASignInFormAreFreed() async throws {
        try await closeTabs(form: true)
    }

    /// Control: a web view Kite never touched (plain configuration, its own controller).
    func testPlainWebViewControllerLifetime() async throws {
        let server = try PredictServer()
        try await server.start()
        defer { server.stop() }
        server.html("/plain", "<title>Plain</title><p>words</p>")
        let browser = try await TestBrowser.browser()
        let ref = Weak()
        do {
            let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: 300), configuration: WKWebViewConfiguration())
            browser.view.addSubview(webView)
            webView.load(URLRequest(url: server.url("/plain")))
            _ = await TestBrowser.wait(timeout: 20) { !webView.isLoading && webView.url != nil }
            ref.webView = webView
            ref.controller = webView.configuration.userContentController
            webView.removeFromSuperview()
        }
        let start = CACurrentMediaTime()
        let freed = await TestBrowser.wait(timeout: 40) { autoreleasepool {}; return ref.webView == nil && ref.controller == nil }
        print("KITE_MEASURE retention plain: web view \(ref.webView == nil ? "freed" : "alive"), controller \(freed ? String(format: "freed after %.1f s", CACurrentMediaTime() - start) : "alive after 40 s")")
    }

    private func closeTabs(form: Bool) async throws {
        let server = try PredictServer()
        try await server.start()
        defer { server.stop() }
        server.html("/page", """
        <title>Page</title><meta name="viewport" content="width=device-width">
        \(form ? "<form><input type=\"email\" name=\"email\"><input type=\"password\" name=\"password\"></form>" : "")
        <p>\(String(repeating: "words ", count: 300))</p><a href="/page?next">next</a>
        """)
        let browser = try await TestBrowser.browser()
        let store = browser.store
        let first = store.selected
        var refs: [Weak] = []
        for index in 0..<6 {
            let tab = store.open(server.url("/page?\(index)"), select: true)
            let loaded = await TestBrowser.wait(timeout: 20) { tab.webView.map { !$0.isLoading && $0.url != nil } ?? false }
            XCTAssertTrue(loaded, "page \(index) loaded")
            try await Task.sleep(for: .milliseconds(300))
            let ref = Weak()
            ref.tab = tab
            ref.webView = tab.webView
            ref.controller = tab.webView?.configuration.userContentController
            refs.append(ref)
        }
        // Each one shown again (snapshots of the others are taken as they leave the screen).
        for ref in refs { if let tab = ref.tab { store.select(tab) }; try await Task.sleep(for: .milliseconds(200)) }
        if let first { store.select(first) }
        for ref in refs { if let tab = ref.tab { store.close(tab) } }
        // Closed tabs may be kept for Undo / Reopen as records (no web view): the web views
        // must go, and the Tab objects too once nothing reopens them.
        let closed = CACurrentMediaTime()
        let viewsFreed = await TestBrowser.wait(timeout: 10) { autoreleasepool {}; return refs.allSatisfy { $0.webView == nil } }
        let controllersFreed = await TestBrowser.wait(timeout: 10) { autoreleasepool {}; return refs.allSatisfy { $0.controller == nil } }
        let views = refs.enumerated().filter { $0.element.webView != nil }.map(\.offset)
        let tabs = refs.enumerated().filter { $0.element.tab != nil }.map(\.offset)
        XCTAssertTrue(viewsFreed, "web views of closed tabs still alive: \(views)")
        XCTAssertTrue(tabs.isEmpty, "closed tabs still alive: \(tabs)")
        print("KITE_MEASURE retention form \(form): tabs alive \(tabs.count) of \(refs.count), web views alive \(views.count), "
              + "content controllers \(controllersFreed ? String(format: "freed after %.1f s", CACurrentMediaTime() - closed) : "alive after 10 s: \(refs.filter { $0.controller != nil }.count)")")
    }
}
