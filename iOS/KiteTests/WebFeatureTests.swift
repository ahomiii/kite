import XCTest
import WebKit
@testable import Kite

/// Web features without network: pages are simulated loads (`loadSimulatedRequest`) or
/// local failures (a closed port on 127.0.0.1).
@MainActor
final class WebFeatureTests: XCTestCase {
    private var store: TabStore!

    private var hosted: [UIView] = []

    override func setUp() async throws {
        store = TabStore(sceneIdentifier: "web-feature-tests-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        hosted.forEach { $0.removeFromSuperview() }
        hosted = []
    }

    /// Puts the web view in the app's window, behind everything (a web view out of any
    /// window is suspended: `inactiveSchedulingPolicy = .suspend`).
    func host(_ webView: WKWebView) {
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        guard let window else { return }
        webView.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        window.insertSubview(webView, at: 0)
        hosted.append(webView)
    }

    // MARK: Helpers

    /// Waits until `condition` holds (polling the run loop).
    func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("timed out: \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    func js(_ source: String, in webView: WKWebView, world: WKContentWorld = .page) async throws -> Any? {
        try await webView.evaluateJavaScript(source, in: nil, contentWorld: world)
    }

    /// A tab showing `html` at `url`, loaded.
    func tab(_ html: String, at url: URL, isPrivate: Bool = false) async throws -> Tab {
        let tab = store.open(nil, isPrivate: isPrivate)
        let webView = tab.ensureWebView()
        host(webView)
        webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: html)
        try await waitUntil("load of \(url)") { webView.url == url && !webView.isLoading }
        return tab
    }

    let articleURL = URL(string: "https://kite.test/2026/kites")!

    // MARK: Safari identity

    func testMobileUserAgentIsSafaris() async throws {
        let tab = try await tab("<p>hi</p>", at: URL(string: "https://kite.test/")!)
        let agent = try await js("navigator.userAgent", in: tab.webView!) as? String ?? ""
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertTrue(agent.hasPrefix("Mozilla/5.0 (iPhone; CPU iPhone OS "), agent)
            XCTAssertTrue(agent.hasSuffix(" like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(MediaCompat.safariVersion) Mobile/15E148 Safari/604.1"), agent)
        } else {
            XCTAssertTrue(agent.contains(device) || agent.contains("Macintosh"), agent)
        }
    }

    func testDesktopUserAgentIsSafarisMacAgent() async throws {
        XCTAssertTrue(MediaCompat.setDesktopApplicationName("x", on: WKWebpagePreferences()), "SPI _setApplicationNameForUserAgentWithModernCompatibility: is gone")
        DesktopSite.values.set(true, for: "desktop.kite.test")
        defer { DesktopSite.values.set(nil, for: "desktop.kite.test") }
        let tab = try await tab("<p>hi</p>", at: URL(string: "https://desktop.kite.test/")!)
        let agent = try await js("navigator.userAgent", in: tab.webView!) as? String ?? ""
        XCTAssertEqual(agent, "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(MediaCompat.safariVersion) Safari/605.1.15")
        let platform = try await js("navigator.platform", in: tab.webView!) as? String
        XCTAssertEqual(platform, "MacIntel")
    }

    func testMobileModeOverride() async throws {
        DesktopSite.values.set(false, for: "mobile.kite.test")
        defer { DesktopSite.values.set(nil, for: "mobile.kite.test") }
        let tab = try await tab("<p>hi</p>", at: URL(string: "https://mobile.kite.test/")!)
        let agent = try await js("navigator.userAgent", in: tab.webView!) as? String ?? ""
        XCTAssertTrue(agent.contains("Mobile/15E148 Safari/604.1"), agent)
    }

    func testNoWebKitObjectInPageWorld() async throws {
        let tab = try await tab("<p>hi</p>", at: URL(string: "https://kite.test/")!)
        let type = try await js("typeof window.webkit", in: tab.webView!) as? String
        XCTAssertEqual(type, "undefined")
        let safari = try await js("typeof window.safari", in: tab.webView!) as? String
        XCTAssertEqual(safari, "undefined", "iOS Safari has no window.safari")
    }

    // MARK: Reader

    func testReaderDetectEnterSettingsLeave() async throws {
        let tab = try await tab(WebFeatureScenarios.articleHTML, at: articleURL)
        let webView = tab.webView!
        try await waitUntil("readerable") { Reader.isAvailable(tab) }
        XCTAssertFalse(Reader.isActive(tab))
        XCTAssertTrue(Panels.readerAvailable(tab))

        Reader.enter(tab)
        try await waitUntil("reader on") { Reader.isActive(tab) && !webView.isLoading }
        let marker = try await js("document.documentElement.dataset.kiteReader", in: webView) as? String
        XCTAssertEqual(marker, "1")
        let heading = try await js("document.querySelector('h1').textContent", in: webView) as? String
        XCTAssertEqual(heading, "The Quiet Craft of Kites")
        let paragraphs = try await js("document.querySelectorAll('.kr-content p').length", in: webView) as? Int ?? 0
        XCTAssertGreaterThanOrEqual(paragraphs, 9)
        let navLinks = try await js("document.querySelectorAll('nav').length", in: webView) as? Int
        XCTAssertEqual(navLinks, 0, "navigation is left out")

        // Settings apply live from the isolated world.
        let oldTheme = Reader.theme, oldSize = Reader.size
        defer { Reader.theme = oldTheme; Reader.size = oldSize }
        Reader.theme = .sepia
        Reader.size = 130
        Reader.applySettings(to: tab)
        try await Task.sleep(nanoseconds: 200_000_000)
        let theme = try await js("document.documentElement.dataset.theme", in: webView) as? String
        XCTAssertEqual(theme, "sepia")
        // The background fades over 0.2 s: read it once the fade is over.
        var background: String?
        for _ in 0..<40 {
            background = try await js("getComputedStyle(document.documentElement).backgroundColor", in: webView) as? String
            if background == "rgb(246, 238, 219)" { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(background, "rgb(246, 238, 219)")
        let scale = try await js("document.documentElement.style.getPropertyValue('--kr-scale')", in: webView) as? String
        XCTAssertEqual(scale, "1.3")

        // Menu while Reader is on.
        let titles = Reader.menu(for: tab).map { ($0 as? UIAction)?.title ?? ($0 as? UIMenu)?.title ?? "" }
        XCTAssertEqual(titles, ["Hide Reader", "Text Size", "Theme", "Font", "Use Reader Automatically"])

        Reader.leave(tab)
        try await waitUntil("reader off") { !Reader.isActive(tab) && !webView.isLoading && webView.url == self.articleURL }
    }

    func testReaderNotOfferedForShortPages() async throws {
        let tab = try await tab("<p>Short.</p>", at: URL(string: "https://short.kite.test/")!)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(Reader.isAvailable(tab))
        XCTAssertTrue(Reader.menu(for: tab).isEmpty)
    }

    func testReaderSizeSteps() {
        let old = Reader.size
        defer { Reader.size = old }
        Reader.size = 100
        XCTAssertEqual(Reader.stepSize(1), 115)
        XCTAssertEqual(Reader.stepSize(-1), 90)
        Reader.size = 200
        XCTAssertEqual(Reader.stepSize(1), 200)
        Reader.size = 70
        XCTAssertEqual(Reader.stepSize(-1), 70)
    }

    // MARK: Zoom

    func testPageZoomStepsAndPerSite() async throws {
        XCTAssertEqual(PageZoom.step(1, 1), 1.15)
        XCTAssertEqual(PageZoom.step(1, -1), 0.85)
        XCTAssertEqual(PageZoom.step(3, 1), 3)
        XCTAssertEqual(PageZoom.step(0.5, -1), 0.5)
        XCTAssertEqual(PageZoom.step(1.75, 0), 1)
        XCTAssertEqual(PageZoom.percent(1.15), "115%")

        let tab = try await tab("<p>zoom</p>", at: URL(string: "https://www.zoom.kite.test/a")!)
        defer { PageZoom.values.set(nil, for: "zoom.kite.test") }
        PageZoom.set(1.25, for: tab)
        XCTAssertEqual(tab.webView!.pageZoom, 1.25, accuracy: 0.001)
        XCTAssertEqual(PageZoom.values.saved["zoom.kite.test"], 1.25)
        // Another page of the site opens zoomed.
        let other = try await self.tab("<p>zoom 2</p>", at: URL(string: "https://zoom.kite.test/b")!)
        XCTAssertEqual(other.webView!.pageZoom, 1.25, accuracy: 0.001)
        PageZoom.set(1, for: tab)
        XCTAssertNil(PageZoom.values.saved["zoom.kite.test"])
    }

    func testPrivateSiteValuesStayInMemory() {
        let defaults = UserDefaults(suiteName: "kite-tests-\(UUID().uuidString)")!
        let values = SiteValues<Double>("zoom", defaults: defaults)
        values.set(1.5, for: "a.test")
        values.set(2, for: "a.test", isPrivate: true)
        XCTAssertEqual(values.value(for: "a.test"), 1.5)
        XCTAssertEqual(values.value(for: "a.test", isPrivate: true), 2)
        values.set(nil, for: "a.test", isPrivate: true)
        XCTAssertNil(values.value(for: "a.test", isPrivate: true), "private reset shadows the saved value")
        values.set(3, for: "b.test", isPrivate: true)
        XCTAssertNil(SiteValues<Double>("zoom", defaults: defaults).value(for: "b.test"), "private values never reach disk")
        XCTAssertEqual(SiteValues<Double>("zoom", defaults: defaults).value(for: "a.test"), 1.5)
        values.forgetPrivate()
        XCTAssertEqual(values.value(for: "a.test", isPrivate: true), 1.5)
        XCTAssertNil(values.value(for: "b.test", isPrivate: true))
    }

    func testSiteKey() {
        XCTAssertEqual(SiteKey.host(URL(string: "https://www.Apple.com/x")), "apple.com")
        XCTAssertEqual(SiteKey.host(URL(string: "http://localhost:8080/")), "localhost")
        XCTAssertNil(SiteKey.host(URL(string: "about:blank")))
        XCTAssertNil(SiteKey.host(URL(string: "data:text/html,hi")))
    }

    // MARK: Error pages

    func testConnectionErrorPageAndRetry() async throws {
        let tab = store.open(nil)
        let failing = URL(string: "http://127.0.0.1:61234/page")!
        tab.load(failing)
        let webView = tab.webView!
        host(webView)
        try await waitUntil("error page") { tab.features.errorPage != nil && !webView.isLoading && webView.url == failing }
        try await Task.sleep(nanoseconds: 300_000_000)
        let first = tab.features.errorPage!
        XCTAssertEqual(first.kind, .cannotConnect, "\(tab.features.lastErrorForTesting.map { "\($0.domain) \($0.code)" } ?? "")")
        let title = try await js("document.querySelector('h1').textContent", in: webView) as? String
        XCTAssertEqual(title, "Can’t Connect")
        XCTAssertEqual(tab.url, failing, "the address bar keeps the address")
        let pageWebKit = try await js("typeof window.webkit", in: webView) as? String
        XCTAssertEqual(pageWebKit, "undefined", "the error page's handler is in Kite's world only")
        // A page-world click does nothing it couldn't do anyway; the Kite world wires the button.
        _ = try await js("document.querySelector('[data-action=reload]').click(); 1", in: webView)
        try await waitUntil("retried") { (tab.features.errorPage?.token ?? first.token) != first.token }
    }

    /// A load that ends on Kite's error page is not a visit (history, Frequently Visited);
    /// the page that replaces it is.
    func testFailedLoadIsNotAVisit() async throws {
        let tab = store.open(nil)
        let failing = URL(string: "http://127.0.0.1:61235/never")!
        tab.load(failing)
        let webView = tab.webView!
        host(webView)
        try await waitUntil("error page") { tab.features.errorPage != nil && !webView.isLoading && webView.url == failing }
        XCTAssertTrue(BrowserData.isFailedLoad(tab), "the error page is not a visit")
        let real = URL(string: "https://kite.test/real")!
        webView.loadSimulatedRequest(URLRequest(url: real), responseHTML: "<title>Real</title><p>Here")
        try await waitUntil("real page") { webView.url == real && !webView.isLoading }
        XCTAssertNil(tab.features.errorPage)
        XCTAssertFalse(BrowserData.isFailedLoad(tab), "a page that loaded is a visit")
    }

    func testErrorKinds() {
        func kind(_ code: Int) -> ErrorPages.Kind { ErrorPages.kind(of: NSError(domain: NSURLErrorDomain, code: code)) }
        XCTAssertEqual(kind(NSURLErrorNotConnectedToInternet), .offline)
        XCTAssertEqual(kind(NSURLErrorCannotFindHost), .serverNotFound)
        XCTAssertEqual(kind(NSURLErrorTimedOut), .timedOut)
        XCTAssertEqual(kind(NSURLErrorServerCertificateUntrusted), .certificate)
        XCTAssertEqual(kind(NSURLErrorServerCertificateHasBadDate), .certificate)
        XCTAssertEqual(kind(NSURLErrorSecureConnectionFailed), .secureConnection, "TLS failure without a certificate isn't clickable")
        XCTAssertEqual(kind(NSURLErrorHTTPTooManyRedirects), .tooManyRedirects)
        XCTAssertEqual(ErrorPages.kind(of: NSError(domain: "WebKitErrorDomain", code: 101)), .generic)
    }

    func testCertificatePageOffersProceedOnlyWithCertificate() {
        let text = ErrorPages.text(for: .certificate, host: "bad.test", error: NSError(domain: NSURLErrorDomain, code: -1202))
        let with = ErrorPages.page(text, kind: .certificate, host: "bad.test", url: URL(string: "https://bad.test/")!,
                                   canGoBack: true, canProceed: true, token: "t")
        let without = ErrorPages.page(text, kind: .certificate, host: "bad.test", url: URL(string: "https://bad.test/")!,
                                      canGoBack: true, canProceed: false, token: "t")
        XCTAssertTrue(with.contains("data-action=\"proceed\""))
        XCTAssertTrue(with.contains("Go Back"))
        XCTAssertFalse(without.contains("data-action=\"proceed\""))
        XCTAssertFalse(with.contains("<script"), "error pages run no page script")
        let escaped = ErrorPages.page(text, kind: .generic, host: "<b>", url: URL(string: "https://x.test/?q=%3Cscript%3E")!,
                                      canGoBack: false, canProceed: false, token: "t")
        XCTAssertFalse(escaped.contains("<b>"))
    }

    func testCertificateExceptions() {
        CertificateExceptions.reset()
        defer { CertificateExceptions.reset() }
        XCTAssertFalse(CertificateExceptions.isBypassed(host: "bad.test", isPrivate: false))
        CertificateExceptions.allow(host: "Bad.test", fingerprint: Data([1, 2]), isPrivate: false)
        XCTAssertTrue(CertificateExceptions.isBypassed(host: "bad.test", isPrivate: false))
        XCTAssertFalse(CertificateExceptions.isBypassed(host: "bad.test", isPrivate: true), "private tabs keep their own list")
        CertificateExceptions.allow(host: "bad.test", fingerprint: Data([3]), isPrivate: true)
        CertificateExceptions.forgetPrivate()
        XCTAssertFalse(CertificateExceptions.isBypassed(host: "bad.test", isPrivate: true))
        XCTAssertTrue(CertificateExceptions.isBypassed(host: "bad.test", isPrivate: false))
    }

    // MARK: Other apps

    func testExternalAppLinksGoThroughThePrompt() async throws {
        var opened: [(URL, String?)] = []
        ExternalApps.testHook = { opened.append(($0, $1)) }
        defer { ExternalApps.testHook = nil }
        let tab = try await tab("<a id=a href='itms-apps://apps.apple.com/app/id1'>app</a>", at: URL(string: "https://www.apps.kite.test/")!)
        _ = try await js("document.getElementById('a').click(); 1", in: tab.webView!)
        try await waitUntil("external link") { !opened.isEmpty }
        XCTAssertEqual(opened.first?.0.scheme, "itms-apps")
        XCTAssertEqual(opened.first?.1, "apps.kite.test")
        XCTAssertEqual(tab.webView!.url?.host, "www.apps.kite.test", "the page stays")
        XCTAssertEqual(ExternalApps.appName(for: "itms-apps"), "App Store")
        XCTAssertNil(ExternalApps.appName(for: "someapp"))
        XCTAssertTrue(ExternalApps.direct.contains("tel"))
    }

    // MARK: Downloads

    func testSafeFilenames() {
        XCTAssertEqual(Downloads.safeFilename("a/b:c.pdf"), "a-b-c.pdf")
        XCTAssertEqual(Downloads.safeFilename("..hidden"), "hidden")
        XCTAssertEqual(Downloads.safeFilename(""), "Download")
        XCTAssertEqual(Downloads.safeFilename("Report", extension: "pdf"), "Report.pdf")
        XCTAssertEqual(Downloads.safeFilename("Report.PDF", extension: "pdf"), "Report.pdf")
        XCTAssertEqual(Downloads.safeFilename(String(repeating: "x", count: 300) + ".zip").count, 124)
    }

    func testSaveFileNumbersDuplicates() throws {
        let name = "kite-test-\(UUID().uuidString.prefix(6)).txt"
        let first = try XCTUnwrap(Downloads.shared.saveFile(Data("a".utf8), name: name, source: nil, isPrivate: false))
        let second = try XCTUnwrap(Downloads.shared.saveFile(Data("b".utf8), name: name, source: nil, isPrivate: false))
        defer {
            for item in Downloads.shared.items where item.fileURL == first || item.fileURL == second { Downloads.shared.remove(item, deleteFile: true) }
        }
        XCTAssertEqual(first.deletingLastPathComponent(), Downloads.folder)
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(second.lastPathComponent.hasSuffix(" 2.txt"), second.lastPathComponent)
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "b")
        XCTAssertTrue(Downloads.folder.path.contains("/Documents/Downloads"))
        let info = Bundle.main.infoDictionary ?? [:]
        XCTAssertEqual(info["UIFileSharingEnabled"] as? Bool, true)
        XCTAssertEqual(info["LSSupportsOpeningDocumentsInPlace"] as? Bool, true)
    }

    func testDownloadOfLinkedFile() async throws {
        let tab = try await tab("<p>dl</p>", at: URL(string: "https://dl.kite.test/")!)
        let before = Downloads.shared.items.count
        let payload = "kite,download,test"
        let url = URL(string: "data:text/csv;base64," + Data(payload.utf8).base64EncodedString())!
        Downloads.shared.start(url, in: tab)
        try await waitUntil("download finished", timeout: 15) {
            Downloads.shared.items.count > before && Downloads.shared.items.last?.state == .finished
        }
        let item = Downloads.shared.items.last!
        defer { Downloads.shared.remove(item, deleteFile: true) }
        let file = try XCTUnwrap(item.fileURL)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), payload)
        XCTAssertEqual(file.deletingLastPathComponent(), Downloads.folder)
    }

    func testPDFOfPage() async throws {
        let tab = try await tab(WebFeatureScenarios.articleHTML, at: articleURL)
        var saved: URL?
        var done = false
        Share.savePDF(tab, in: nil) { url in saved = url; done = true }
        try await waitUntil("pdf", timeout: 15) { done }
        let file = try XCTUnwrap(saved)
        defer { for item in Downloads.shared.items where item.fileURL == file { Downloads.shared.remove(item, deleteFile: true) } }
        let data = try Data(contentsOf: file)
        XCTAssertTrue(data.starts(with: Data("%PDF".utf8)))
        XCTAssertGreaterThan(data.count, 2000)
        XCTAssertEqual(file.pathExtension, "pdf")
    }

    // MARK: Menus

    func testLinkMenuMatchesSafari() async throws {
        let tab = store.open(nil)
        let link = ContextMenus.Element(link: URL(string: "https://kite.test/a")!)
        let titles = ContextMenus.menuElements(for: tab, element: link).flatMap { ($0 as! UIMenu).children.map { ($0 as! UIAction).title } }
        var expected = ["Open in New Tab", "Open in Background", "Open in New Private Tab"]
        if ContextMenus.supportsWindows { expected.append("Open in New Window") }
        expected += ["Download Linked File", "Add to Reading List", "Copy Link", "Share…"]
        XCTAssertEqual(titles, expected)

        let privateTab = store.open(nil, isPrivate: true)
        let privateTitles = ContextMenus.menuElements(for: privateTab, element: link).flatMap { ($0 as! UIMenu).children.map { ($0 as! UIAction).title } }
        XCTAssertFalse(privateTitles.contains("Open in New Private Tab"))

        let image = ContextMenus.Element(link: nil, imageURL: URL(string: "https://kite.test/i.png")!)
        let imageTitles = ContextMenus.menuElements(for: tab, element: image).flatMap { ($0 as! UIMenu).children.map { ($0 as! UIAction).title } }
        XCTAssertEqual(imageTitles, ["Save to Photos", "Copy Image", "Share Image…", "Open Image in New Tab"])
        XCTAssertNil(ContextMenus.configuration(for: tab, element: ContextMenus.Element(link: nil)))
        XCTAssertEqual(ContextMenus.menuTitle(URL(string: "https://kite.test/a?b")!), "kite.test/a?b")
        XCTAssertTrue(WKContextMenuElementInfo.instancesRespond(to: NSSelectorFromString("_activatedElementInfo")),
                      "SPI for the pressed image is gone")
    }

    func testPageMenuSections() async throws {
        let tab = try await tab(WebFeatureScenarios.articleHTML, at: articleURL)
        guard let browser = BrowserViewController.all.first else { throw XCTSkip("no window") }
        let menu = PageMenu.menu(for: tab, in: browser)
        let titles = menu.children.flatMap { ($0 as? UIMenu)?.children ?? [] }.map { ($0 as? UIAction)?.title ?? ($0 as? UIMenu)?.title ?? "?" }
        for title in ["Find on Page", "Website Settings"] {
            XCTAssertTrue(titles.contains(title), "\(title) missing from \(titles)")
        }
        XCTAssertTrue(titles.contains("Request Desktop Website") || titles.contains("Request Mobile Website"))
        // Copying, saving files and printing are in the share sheet; nothing says nothing was blocked.
        for title in ["Copy Link", "Save as PDF", "Print…", "No Trackers Blocked on This Page"] {
            XCTAssertFalse(titles.contains(title), "\(title) in \(titles)")
        }
        let named = titles.filter { !$0.isEmpty }
        XCTAssertEqual(Set(named).count, named.count, "nothing twice: \(named)")
        // One group per kind of thing (page tools, the site, saving, app), not one per feature.
        XCTAssertLessThanOrEqual(menu.children.count, 4)
    }

    // MARK: Permissions

    func testPermissionDecisions() async throws {
        let site = "perm-\(UUID().uuidString.prefix(6)).test"
        defer { for kind in SitePermissions.Kind.allCases { SitePermissions.set(.ask, kind, site: site, isPrivate: false) } }
        XCTAssertEqual(SitePermissions.decision(.camera, site: site, isPrivate: false), .ask)
        SitePermissions.set(.allow, .camera, site: site, isPrivate: false)
        SitePermissions.set(.allow, .microphone, site: site, isPrivate: false)
        let tab = store.open(nil)
        let allowed = await SitePermissions.request([.camera, .microphone], site: site, tab: tab)
        XCTAssertTrue(allowed, "remembered: no prompt")
        SitePermissions.set(.deny, .microphone, site: site, isPrivate: false)
        let denied = await SitePermissions.request([.camera, .microphone], site: site, tab: tab)
        XCTAssertFalse(denied)
        XCTAssertTrue(SitePermissions.sites.contains(site))
        SitePermissions.set(.allow, .location, site: site, isPrivate: true)
        XCTAssertEqual(SitePermissions.decision(.location, site: site, isPrivate: true), .allow)
        XCTAssertEqual(SitePermissions.decision(.location, site: site, isPrivate: false), .ask)
        XCTAssertEqual(PermissionPrompt.message([.camera, .microphone]), "use your camera and microphone")
        XCTAssertEqual(PermissionPrompt.message([.location]), "use your current location")
    }

    func testUIDelegateAnswersPermissionCallbacks() {
        let delegate = store.open(nil).webDelegate
        for selector in ["webView:requestMediaCapturePermissionForOrigin:initiatedByFrame:type:decisionHandler:",
                         "_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:",
                         "webView:requestDeviceOrientationAndMotionPermissionForOrigin:initiatedByFrame:decisionHandler:",
                         "webView:contextMenuConfigurationForElement:completionHandler:"] {
            XCTAssertTrue(delegate.responds(to: NSSelectorFromString(selector)), selector)
        }
    }

    // MARK: Handoff

    func testHandoffActivity() {
        let tab = store.open(URL(string: "https://kite.test/page")!, title: "Page")
        let activity = Handoff.activity(for: tab)
        XCTAssertEqual(activity?.activityType, NSUserActivityTypeBrowsingWeb)
        XCTAssertEqual(activity?.webpageURL, URL(string: "https://kite.test/page")!)
        XCTAssertEqual(activity?.isEligibleForHandoff, true)
        XCTAssertNil(Handoff.activity(for: store.open(URL(string: "https://kite.test/p")!, isPrivate: true)))
        XCTAssertNil(Handoff.activity(for: store.open(nil)))
        XCTAssertEqual(TextSelectionSearch.title(for: .duckDuckGo), "Search with DuckDuckGo")
    }

    // MARK: Find

    func testFindInteraction() async throws {
        let tab = try await tab(WebFeatureScenarios.articleHTML, at: articleURL)
        guard let browser = BrowserViewController.all.first else { throw XCTSkip("no window") }
        let previous = browser.store.selected
        // Not this test's window: just the API.
        let webView = tab.webView!
        XCTAssertTrue(webView.isFindInteractionEnabled, "on for every page (⌘F)")
        XCTAssertNotNil(webView.findInteraction)
        _ = previous
    }
}
