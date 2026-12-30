import WebKit
import XCTest
@testable import Kite

/// Bugs fixed around pages: error pages, HTTPS-First, the spare web view, permission sheets,
/// toasts and picked suggestions.
@MainActor
final class RegressionPageTests: RegressionWindowTestCase {
    /// The offline page reloaded in a loop where the network looks up already (a captive portal).
    func testTheOfflinePageDoesNotReloadWhileTheNetworkLooksUp() async throws {
        let server = try HeaderServer()
        try await server.start()
        defer { server.stop() }
        server.html("/page", "<p>page")
        let url = try XCTUnwrap(URL(string: server.base + "/page"))
        let browser = try makeBrowser()
        let tab = browser.store.open(nil)
        tab.ensureWebView()
        ErrorPages.show(NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: [NSURLErrorFailingURLErrorKey: url]), in: tab)
        let shown = await TestBrowser.wait(timeout: 10) { tab.webView.map { !$0.isLoading && $0.url == url } ?? false }
        XCTAssertTrue(shown)
        XCTAssertEqual(tab.features.errorPage?.kind, .offline)
        // The network monitor answers "up" within a moment of being started.
        await spin(0.8)
        XCTAssertEqual(tab.features.errorPage?.kind, .offline, "the page stays until the network was down and came back")
        XCTAssertEqual(server.requestCount("/page"), 0)
    }

    /// Back on a new tab's first page led to an empty page: the spare web view's own.
    func testNoBlankPageBehindTheFirstPageOfANewTab() async throws {
        let server = try HeaderServer()
        try await server.start()
        defer { server.stop() }
        server.html("/first", "<title>First</title><p>first")
        let browser = try await TestBrowser.browser()
        browser.view.window?.makeKey()
        let tab = browser.store.open(nil, isPrivate: false, select: true)
        defer { TestBrowser.close(tab) }
        WebEngine.shared.dropSpareWebView()
        WebEngine.shared.prepareSpareWebView(isPrivate: false)
        await TestBrowser.wait(timeout: 10) { WebEngine.shared.spareForBench.map { !$0.isLoading && $0.url != nil } ?? false }
        let spare = try XCTUnwrap(WebEngine.shared.spareForBench)
        browser.navigate(server.base + "/first")
        XCTAssertTrue(tab.webView === spare, "the new tab's page loads in the spare")
        let loaded = await TestBrowser.wait(timeout: 15) { !spare.isLoading && spare.url?.path == "/first" }
        XCTAssertTrue(loaded)
        let clean = await TestBrowser.wait(timeout: 1) { !spare.canGoBack }
        XCTAssertTrue(clean, "\(spare.backForwardList.backList.map(\.url))")
        XCTAssertFalse(tab.canGoBack)
    }

    /// A slow HTTPS site was taken for one without HTTPS and loaded over http for the rest of
    /// the session.
    func testASlowSiteThatSpeaksTLSStaysOnHTTPS() async throws {
        guard #available(iOS 18.2, *) else { throw XCTSkip("iOS 18.2+") }
        // Resolves to 127.0.0.1; an exempt local name would never be upgraded.
        let host = "localtest.me"
        let resolves = await Task.detached { () -> Bool in
            var info: UnsafeMutablePointer<addrinfo>?
            defer { if let info { freeaddrinfo(info) } }
            return getaddrinfo(host, nil, nil, &info) == 0
        }.value
        try XCTSkipUnless(resolves, "no DNS for \(host)")
        let server = try HeaderServer()
        try await server.start()
        defer { server.stop() }
        server.html("/slow", "<p>plain")
        server.holdsTLS = true
        let bound = HTTPSFirst.bound, on = Preferences.shared.httpsFirst
        defer {
            HTTPSFirst.bound = bound
            HTTPSFirst.allowsAnyPortForTesting = false
            HTTPSFirst.resetForTesting()
            Preferences.shared.httpsFirst = on
        }
        HTTPSFirst.resetForTesting()
        HTTPSFirst.allowsAnyPortForTesting = true
        HTTPSFirst.bound = 0.5
        Preferences.shared.httpsFirst = true
        let browser = try makeBrowser()
        let tab = browser.store.open(nil)
        let webView = tab.ensureWebView()
        // The site answered TLS in an earlier load (a server-trust challenge reached the tab).
        final class Sender: NSObject, URLAuthenticationChallengeSender {
            func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
            func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
            func cancel(_ challenge: URLAuthenticationChallenge) {}
        }
        let space = URLProtectionSpace(host: host, port: Int(server.port), protocol: "https", realm: nil,
                                       authenticationMethod: NSURLAuthenticationMethodServerTrust)
        _ = await tab.webDelegate.webView(webView, respondTo: URLAuthenticationChallenge(
            protectionSpace: space, proposedCredential: nil, previousFailureCount: 0, failureResponse: nil, error: nil, sender: Sender()))
        webView.load(URLRequest(url: try XCTUnwrap(URL(string: "http://\(host):\(server.port)/slow"))))
        let tried = await TestBrowser.wait(timeout: 15) { server.tlsAttempts > 0 }
        XCTAssertTrue(tried)
        await spin(HTTPSFirst.bound + 0.4)
        XCTAssertFalse(HTTPSFirst.didFallBack(host, isPrivate: false))
        XCTAssertEqual(server.requestCount("/slow"), 0, "not asked for over http")
        webView.stopLoading()
    }

    /// The permission sheet was too short for its buttons, or half empty.
    func testThePermissionSheetIsAsTallAsItsContent() async throws {
        for kinds in [[SitePermissions.Kind.location], [.camera, .microphone]] {
            let browser = try makeBrowser()
            let answer = Task { await PermissionPrompt.ask(kinds, site: "a-rather-long-name.of-a-site.example.com", in: browser) }
            let shown = await TestBrowser.wait(timeout: 10) { (browser.presentedViewController as? PermissionPrompt)?.viewIfLoaded?.window != nil }
            XCTAssertTrue(shown)
            let prompt = try XCTUnwrap(browser.presentedViewController as? PermissionPrompt)
            await spin(0.6)
            prompt.view.layoutIfNeeded()
            let allow = try XCTUnwrap(Look.find("permission.allow", in: prompt.view))
            let title = try XCTUnwrap(Look.stored("titleLabel", of: prompt, as: UILabel.self))
            let needed = title.sizeThatFits(CGSize(width: title.bounds.width, height: .greatestFiniteMagnitude)).height
            XCTAssertGreaterThanOrEqual(title.bounds.height, needed - 1, "the whole question")
            let end = allow.convert(allow.bounds, to: prompt.view).maxY
            let room = prompt.view.bounds.height - prompt.view.safeAreaInsets.bottom - end
            XCTAssertGreaterThanOrEqual(room, 8, "the buttons are clear of the edge")
            XCTAssertLessThanOrEqual(room, 30, "and nothing is empty under them")
            (Look.find("permission.deny", in: prompt.view) as? UIButton)?.sendActions(for: .primaryActionTriggered)
            let (allowed, _) = await answer.value
            XCTAssertFalse(allowed)
            await TestBrowser.wait(timeout: 8) { browser.presentedViewController == nil }
        }
    }

    /// A toast's text broke into a narrow column of several lines.
    func testAToastIsOneLine() throws {
        let browser = try makeBrowser()
        Toast.show("Downloading \u{201C}a-long-name-of-a-file-that-does-not-fit-on-one-line-2026.pdf\u{201D}", symbol: "arrow.down.circle",
                   in: browser, actionTitle: "Show")
        let toast = try XCTUnwrap(Look.find("toast", in: browser.view))
        browser.view.layoutIfNeeded()
        toast.layoutIfNeeded()
        let label = try XCTUnwrap(Look.stored("label", of: toast, as: UILabel.self))
        XCTAssertLessThan(label.bounds.height, label.font.lineHeight * 1.5)
        XCTAssertGreaterThan(label.bounds.width, 180, "in the room there is")
        XCTAssertLessThanOrEqual(toast.bounds.height, 60)
        toast.removeFromSuperview()
    }

    /// A tapped search suggestion ":w kite" was searched for as it stands; only Return knew
    /// the keyword.
    func testATappedSuggestionUsesItsSearchKeyword() throws {
        let browser = try makeBrowser()
        func opened(_ query: String) -> URL? {
            SuggestionsController.open(Suggestion(kind: .search, title: query, query: query), in: browser)
            let tab = browser.store.selected
            tab?.webView?.stopLoading()   // before WebKit asks whether it may load: nothing is sent
            return tab?.url
        }
        XCTAssertEqual(opened(":w kite")?.host, "en.wikipedia.org")
        XCTAssertEqual(opened("node.js"), Preferences.shared.searchEngine.searchURL(for: "node.js"), "anything else is a search")
    }
}
