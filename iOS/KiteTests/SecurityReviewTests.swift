import WebKit
import XCTest
@testable import Kite

/// The fixes of the security and privacy review (iPhone and iPad): what a page, a file or a
/// link from another app cannot make Kite show or do.
@MainActor
final class SecurityReviewTests: XCTestCase {
    private var opened: [Tab] = []

    override func tearDown() async throws {
        for tab in opened { TestBrowser.close(tab) }
        opened = []
    }

    private func openTab() async throws -> Tab {
        let tab = try await TestBrowser.openTab()
        opened.append(tab)
        return tab
    }

    // MARK: Finding 2: the address shows no page-chosen text

    func testAddressTextIsNeverChosenByThePage() {
        func text(_ string: String, full: Bool = false) -> String { Tab.addressText(for: URL(string: string), fullURL: full) }
        XCTAssertEqual(text("https://www.apple.com/iphone"), "apple.com")
        XCTAssertEqual(text("https://www.apple.com/iphone", full: true), "https://www.apple.com/iphone")
        XCTAssertEqual(text("blob:https://evil.example/6c1e4f3a-1b2c-4d5e-8f90-123456789abc"), "evil.example")
        XCTAssertEqual(text("blob:null/6c1e4f3a-1b2c-4d5e-8f90-123456789abc"), Tab.dataLabel)
        XCTAssertEqual(text("data:text/html;base64,PHRpdGxlPmFjY291bnRzLmdvb2dsZS5jb208L3RpdGxlPg==", full: true), Tab.dataLabel)
        XCTAssertEqual(text("file:///private/var/mobile/Containers/Data/x/Report.html"), "Report.html")
        XCTAssertEqual(text("about:blank?x"), "")
        XCTAssertEqual(text("about:srcdoc"), "")
    }

    func testPillAndFieldShowTheBlobsCreatorNotItsTitle() {
        let tab = Tab(url: URL(string: "blob:https://evil.example/6c1e4f3a-1b2c-4d5e-8f90-123456789abc"), isPrivate: false)
        tab.title = "accounts.google.com"
        let pill = PhoneAddressPill(frame: CGRect(x: 0, y: 0, width: 300, height: 48))
        pill.show(tab: tab)
        XCTAssertEqual(pill.accessibilityValue, "evil.example")
        let blank = Tab(url: URL(string: "about:blank?x"), isPrivate: false)
        blank.title = "accounts.google.com"
        pill.show(tab: blank)
        XCTAssertEqual(pill.accessibilityValue, "", "an about: page shows nothing, not its title")
        let data = Tab(url: URL(string: "data:text/html,<title>accounts.google.com</title>"), isPrivate: false)
        data.title = "accounts.google.com"
        pill.show(tab: data)
        XCTAssertEqual(pill.accessibilityValue, Tab.dataLabel)
        // The iPad field (and the pill) go through AddressField.displayText.
        XCTAssertEqual(AddressField.displayText(for: data), Tab.dataLabel)
        XCTAssertEqual(AddressField.displayText(for: tab), "evil.example")
        XCTAssertEqual(AddressField.displayText(for: blank), "")
    }

    func testABlobPageNamingAnotherSiteShowsItsCreator() async throws {
        let tab = try await openTab()
        let loaded = await TestBrowser.load(tab, html: "<p>x</p>", as: "https://evil.example/start")
        XCTAssertTrue(loaded)
        _ = await TestBrowser.js(tab, """
            location = URL.createObjectURL(new Blob(['<title>accounts.google.com</title><p>Sign in</p>'], {type: 'text/html'})); return 1
            """)
        let navigated = await TestBrowser.wait(timeout: 5) { tab.url?.scheme == "blob" && tab.title == "accounts.google.com" }
        XCTAssertTrue(navigated, "the page went to its blob (\(tab.url?.absoluteString ?? "-"), \(tab.title))")
        XCTAssertEqual(tab.displayHost, "evil.example")
    }

    // MARK: Findings 4 and 5: files and links from other apps

    func testOnlyWebPagesOpenFromOtherApps() {
        func opened(_ text: String) -> String? { BrowserViewController.externalWebURL(URL(string: text)!)?.absoluteString }
        XCTAssertEqual(opened("https://kite.test/a"), "https://kite.test/a")
        XCTAssertEqual(opened("kites://kite.test/a"), "https://kite.test/a")
        XCTAssertEqual(opened("kite://kite.test/a"), "http://kite.test/a")
        XCTAssertEqual(opened("kite://open?url=https%3A%2F%2Fkite.test%2Fb"), "https://kite.test/b")
        for bad in ["kite://open?url=data%3Atext%2Fhtml%2C%3Ch1%3Ex", "kite://open?url=javascript%3Aalert(1)",
                    "kite://open?url=file%3A%2F%2F%2Fetc%2Fhosts", "kite://open?url=blob%3Ahttps%3A%2F%2Fa.example%2Fx",
                    "data:text/html,x", "file:///etc/hosts", "javascript:alert(1)", "about:blank"] {
            XCTAssertNil(opened(bad), bad)
        }
    }

    func testOpenURLIntentRefusesOtherSchemes() async throws {
        let browser = try await TestBrowser.browser()
        let before = browser.store.visibleTabs.count
        var open = OpenURLInKiteIntent()
        let refused = URL(string: "data:text/html,<title>accounts.google.com</title>")!
        open.url = refused
        _ = try await open.perform()
        XCTAssertEqual(browser.store.visibleTabs.count, before)
        XCTAssertFalse(browser.store.allTabs.contains { $0.url == refused })
    }

    private func archive(claiming html: String, at address: String) async throws -> URL {
        let maker = try await openTab()
        let loaded = await TestBrowser.load(maker, html: html, as: address)
        XCTAssertTrue(loaded)
        let data: Data = try await withCheckedThrowingContinuation { done in
            maker.webView!.createWebArchiveData { done.resume(with: $0) }
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Victim.webarchive")
        try data.write(to: file)
        let copy = try XCTUnwrap(OpenFiles.openable(file))
        try? FileManager.default.removeItem(at: folder)
        addTeardownBlock { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        return copy
    }

    /// What WebKit does with a web archive (printed as facts), and that Kite opens one as a file:
    /// no script of it runs, the address is the file. The archive keeps the document as its
    /// script left it ("static ran"): a script running again makes it "static ran ran".
    func testWebArchiveFromAnotherApp() async throws {
        let browser = try await TestBrowser.browser()
        let store = browser.store
        let dataStore = WKWebsiteDataStore.default()
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.domain: "victim.example", .path: "/", .name: "secret", .value: "s3cret"]))
        await dataStore.httpCookieStore.setCookie(cookie)
        defer { Task { @MainActor in await dataStore.httpCookieStore.deleteCookie(cookie) } }
        let html = "<title>static</title><script>document.title += ' ran'</script><p>Sign in</p>"
        let copy = try await archive(claiming: html, at: "https://victim.example/login")

        // WebKit alone, read access to the folder: scripts on, then off for the file's navigation.
        for scriptsOff in [false, true] {
            let delegate = FileScriptsOff(off: scriptsOff)
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 600), configuration: WKWebViewConfiguration())
            view.navigationDelegate = delegate
            browser.view.window?.insertSubview(view, at: 0)
            view.loadFileURL(copy, allowingReadAccessTo: copy.deletingLastPathComponent())
            _ = await TestBrowser.wait(timeout: 10) { !view.isLoading && view.url != nil }
            try await Task.sleep(for: .milliseconds(300))
            let page = try? await view.evaluateJavaScript("location.origin + ' ' + location.href + ' cookie=' + document.cookie")
            print("WEBARCHIVE FACTS (WebKit, scripts \(scriptsOff ? "off" : "on")): url=\(view.url?.lastPathComponent ?? "nil") title=\(view.title ?? "nil") page=\(String(describing: page)) policies=\(delegate.asked)")
            view.removeFromSuperview()
            withExtendedLifetime(delegate) {}
        }

        // Kite.
        browser.open(file: copy)
        let tab = try XCTUnwrap(store.visibleTabs.last { $0.url == copy || $0.url?.host == "victim.example" })
        opened.append(tab)
        let loaded = await TestBrowser.wait(timeout: 10) { tab.webView.map { !$0.isLoading && $0.url != nil } ?? false }
        XCTAssertTrue(loaded)
        try await Task.sleep(for: .milliseconds(300))
        let kitePage = try? await tab.webView?.evaluateJavaScript("location.origin + ' ' + location.href + ' cookie=' + document.cookie")
        print("WEBARCHIVE FACTS (Kite): webView.url=\(tab.webView?.url?.lastPathComponent ?? "nil") tab.url=\(tab.url?.lastPathComponent ?? "nil") title=\(tab.title) page=\(String(describing: kitePage))")
        XCTAssertEqual(tab.title, "static ran", "the archive's page shows, and no script of it ran")
        XCTAssertEqual(tab.url?.isFileURL, true, "the tab's address is the file: \(tab.url?.absoluteString ?? "-")")
        XCTAssertEqual(tab.displayHost, "Victim.webarchive")
        // Its frames say victim.example: no login, address or card of that site is offered there.
        XCTAssertFalse(PasswordManager.fills(pageAt: tab.webView?.url))
        XCTAssertTrue(PasswordManager.fills(pageAt: URL(string: "https://victim.example/login")))
    }

    func testHTMLFileOpensWithoutScriptsAndReadsNothingElse() async throws {
        let browser = try await TestBrowser.browser()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Notes.html")
        try "<title>static</title><script>document.title = 'ran'</script><p>notes</p>".write(to: file, atomically: true, encoding: .utf8)
        let copy = try XCTUnwrap(OpenFiles.openable(file))
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        XCTAssertEqual(OpenFiles.readAccess(for: copy), copy.deletingLastPathComponent(), "its own folder")
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("x.html")
        XCTAssertEqual(OpenFiles.readAccess(for: documents), documents, "a download: only itself")
        browser.open(file: copy)
        let tab = try XCTUnwrap(browser.store.visibleTabs.last { $0.url == copy })
        opened.append(tab)
        let titled = await TestBrowser.wait(timeout: 10) { tab.title == "static" && tab.webView?.isLoading == false }
        XCTAssertTrue(titled, "the file shows (\(tab.title))")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(tab.title, "static", "its script did not run")
        XCTAssertEqual(tab.displayHost, "Notes.html")
    }

    // MARK: Finding 7: password files

    func testLeftoverPasswordExportsAreRemovedAndHugeImportsRefused() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SecurityReview-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent(PasswordCSV.exportFolderPrefix + "old")
        let other = root.appendingPathComponent("Other")
        for folder in [old, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data("name,url,username,password".utf8).write(to: old.appendingPathComponent("Kite Passwords.csv"))
        PasswordCSV.removeLeftoverExports(madeBefore: Date().addingTimeInterval(-60), in: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path), "an export of this run stays")
        PasswordCSV.removeLeftoverExports(madeBefore: Date().addingTimeInterval(1), in: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "an earlier run's export goes")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))

        let small = root.appendingPathComponent("small.csv")
        try Data("url,username,password\nhttps://a.example,me,pw\n".utf8).write(to: small)
        XCTAssertNotNil(try? PasswordCSV.readImport(small).get())
        let huge = root.appendingPathComponent("huge.csv")
        FileManager.default.createFile(atPath: huge.path, contents: nil)
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: UInt64(PasswordCSV.maxImportBytes + 1))
        try handle.close()
        guard case .failure(.tooLarge) = PasswordCSV.readImport(huge) else { return XCTFail("a 20 MB+ file is refused unread") }
    }

    // MARK: Finding 8: JavaScript dialogs

    private func presentedAlert(_ browser: BrowserViewController) -> UIAlertController? {
        var top: UIViewController = browser
        while let presented = top.presentedViewController {
            if let alert = presented as? UIAlertController {
                // Only one fully on screen: a tap during its animation would not dismiss it.
                return alert.isBeingPresented || alert.isBeingDismissed || alert.view.window == nil ? nil : alert
            }
            top = presented
        }
        return nil
    }

    /// Runs `title`'s action of `alert` as a tap would, then waits for the alert to be gone.
    private func tap(_ title: String, in alert: UIAlertController) async {
        guard let action = alert.actions.first(where: { $0.title == title }) else { return XCTFail("no \(title) in \(alert.actions.map(\.title))") }
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let block = action.value(forKey: "handler") as AnyObject
        alert.dismiss(animated: false)
        unsafeBitCast(block, to: Handler.self)(action)
        let gone = await TestBrowser.wait(timeout: 3) { alert.presentingViewController == nil }
        XCTAssertTrue(gone, "the tapped dialog went")
    }

    func testBackgroundTabsDialogWaitsAndALoopCanBeStopped() async throws {
        let browser = try await TestBrowser.browser()
        let background = try await openTab()
        let loaded = await TestBrowser.load(background, html: "<p>dialogs</p>", as: "https://dialogs.example/")
        XCTAssertTrue(loaded)
        _ = try await openTab()   // now on screen
        background.webView!.evaluateJavaScript("setTimeout(() => alert('one'), 0); 1", completionHandler: nil)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertNil(presentedAlert(browser), "a background tab's dialog waits for its tab")
        browser.store.select(background)
        let shown = await TestBrowser.wait(timeout: 3) { self.presentedAlert(browser) != nil }
        XCTAssertTrue(shown, "…and shows when the tab does")
        if let alert = presentedAlert(browser) {
            XCTAssertFalse(alert.actions.contains { $0.title == JavaScriptDialogs.blockTitle })
            await tap("Close", in: alert)
        }

        // A page looping alert(): from its third dialog on, the dialog offers to stop them.
        background.webView!.evaluateJavaScript("setTimeout(() => { for (let i = 0; i < 1000; i++) alert('loop ' + i); window.looped = true }, 0); 1",
                                               completionHandler: nil)
        var offered = false
        for _ in 0..<3 {
            guard await TestBrowser.wait(timeout: 3, { self.presentedAlert(browser) != nil }), let alert = presentedAlert(browser) else { break }
            if alert.actions.contains(where: { $0.title == JavaScriptDialogs.blockTitle }) {
                offered = true
                await tap(JavaScriptDialogs.blockTitle, in: alert)
                break
            }
            await tap("Close", in: alert)
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(offered, "the third dialog offers to block the rest")
        let finished = await TestBrowser.wait(timeout: 5) { await TestBrowser.js(background, "return window.looped === true") == "1" }
        XCTAssertTrue(finished, "the loop ran to its end without a dialog")
        XCTAssertNil(presentedAlert(browser))
    }

    // MARK: Finding 6: cards in frames of other sites

    func testCardsInAnotherSitesFrame() {
        XCTAssertTrue(AutofillManager.offersCards(inPage: true, numberField: false), "the page's own name and expiry fields")
        XCTAssertTrue(AutofillManager.offersCards(inPage: false, numberField: true), "a provider's number field")
        XCTAssertFalse(AutofillManager.offersCards(inPage: false, numberField: false), "an ad asking for name and expiry alone")
        XCTAssertFalse(AutofillManager.cardFillAsks(inPage: true, withNumber: false))
        XCTAssertTrue(AutofillManager.cardFillAsks(inPage: true, withNumber: true))
        XCTAssertTrue(AutofillManager.cardFillAsks(inPage: false, withNumber: false), "another site's frame: every card field asks")
    }

    // MARK: Finding 11: what stays on this device

    func testPrivateFoldersStayOutOfBackups() throws {
        for folder in [Predict.defaultDirectory, AppPaths.support] {
            let values = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey])
            XCTAssertEqual(values.isExcludedFromBackup, true, folder.lastPathComponent)
        }
        XCTAssertEqual(AppPaths.support.lastPathComponent, "Autofill")
    }

    func testClearHistoryForgetsTheDownloadList() {
        let downloads = Downloads.shared
        let old = Downloads.Item(filename: "old.pdf", source: URL(string: "https://a.example/old.pdf"), isPrivate: false)
        old.state = .finished
        old.date = Date().addingTimeInterval(-7200)
        let recent = Downloads.Item(filename: "recent.pdf", source: URL(string: "https://a.example/recent.pdf"), isPrivate: false)
        recent.state = .finished
        downloads.appendForTesting(old)
        downloads.appendForTesting(recent)
        defer { downloads.remove(old, deleteFile: false) }
        BrowsingDataCleaner.clear([.downloads], since: Date().addingTimeInterval(-3600), closeTabs: false)
        XCTAssertFalse(downloads.items.contains { $0 === recent }, "the last hour's entries go")
        XCTAssertTrue(downloads.items.contains { $0 === old }, "older ones stay")
    }
}

/// Finding 9: a page loaded ahead of time and never opened leaves no data of its site behind.
@MainActor
final class PreloadTracesTests: PredictTestCase {
    func testMatchingAndHashing() {
        XCTAssertEqual(PreloadTraces.suffixes("a.b.example.com"), ["a.b.example.com", "b.example.com", "example.com"])
        XCTAssertEqual(PreloadTraces.site(URL(string: "https://www.News.example.com/x")!), "news.example.com")
        XCTAssertTrue(PreloadTraces.record("example.com", matches: "news.example.com"))
        XCTAssertFalse(PreloadTraces.record("ample.com", matches: "example.com"))
        XCTAssertEqual(PreloadTraces.hash("example.com"), PreloadTraces.hash("EXAMPLE.com"))
        XCTAssertNotEqual(PreloadTraces.hash("example.com"), PreloadTraces.hash("example.org"))
    }

    private func cookies(_ host: String) async -> [HTTPCookie] {
        await WKWebsiteDataStore.default().httpCookieStore.allCookies().filter { $0.domain.lowercased().contains(host) }
    }

    func testAnUnopenedPagesCookiesGoAndAVisitedSitesStay() async throws {
        PreloadTraces.delay = 0.3
        PreloadTraces.relaunchForTesting()
        defer { PreloadTraces.delay = 10 }
        preloader.allowHTTPForTesting("localhost")
        // The simulator keeps tabs and History of earlier runs: the user "has" no localhost here.
        for browser in BrowserViewController.all {
            for tab in browser.store.allTabs where tab.url?.host == "localhost" { TestBrowser.close(tab) }
        }
        let rows: [HistoryStore.Entry] = await withCheckedContinuation { done in
            HistoryStore.shared.list(query: "localhost", limit: 1000) { done.resume(returning: $0) }
        }
        for row in rows { HistoryStore.shared.delete(url: row.url) }
        HistoryStore.shared.flush()
        server.route("/traced", status: 200, headers: ["Content-Type": "text/html", "Set-Cookie": "trace=1; Path=/; Max-Age=3600"], body: "<p>traced</p>")
        _ = newTab()
        let url = URL(string: "http://localhost:\(server.port)/traced")!
        preloader.preloadPages([url], in: store, load: [true])
        await preloaded(url)
        let set = await TestBrowser.wait(timeout: 5) { await !self.cookies("localhost").isEmpty }
        XCTAssertTrue(set, "the hidden page's site set a cookie")
        // A site the user has open keeps its data.
        server.html("/kept", "<p>kept</p>")
        let kept = try XCTUnwrap(HTTPCookie(properties: [.domain: "127.0.0.1", .path: "/", .name: "mine", .value: "1"]))
        await WKWebsiteDataStore.default().httpCookieStore.setCookie(kept)
        let shown = try await tab(showing: "/kept")
        XCTAssertNotNil(shown.webView)
        PreloadTraces.noteUnopened([server.url("/kept")])
        preloader.dropAll()
        let gone = await TestBrowser.wait(timeout: 20) { await self.cookies("localhost").isEmpty }
        XCTAssertTrue(gone, "dropped unopened: its site's cookies are removed")
        if !gone {
            let names = await WKWebsiteDataStore.default().dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()).map(\.displayName)
            print("PRELOAD TRACES records: \(names.sorted()) pending \(PreloadTraces.pendingForTesting) last \(String(describing: PreloadTraces.lastRemoval))")
        }
        let stillThere = await cookies("127.0.0.1").contains { $0.name == "mine" }
        XCTAssertTrue(stillThere, "a site open in a tab keeps its data")
        await WKWebsiteDataStore.default().httpCookieStore.deleteCookie(kept)
        XCTAssertEqual(PreloadTraces.lastLookup?.matched, 1, "localhost's record, nothing else")
        if let lookup = PreloadTraces.lastLookup {
            print("PRELOAD TRACES lookup: \(lookup.records) records, \(lookup.matched) matched, \(Int(lookup.seconds * 1000)) ms")
        }
        // WebKit's completion of the removal can come long after the data is gone (simulator).
        _ = await TestBrowser.wait(timeout: 5) { PreloadTraces.lastRemoval != nil }
        print("PRELOAD TRACES removal reported done: \(PreloadTraces.lastRemoval.map { "\(Int($0.seconds * 1000)) ms" } ?? "not within 5 s of the data going")")
        XCTAssertTrue(PreloadTraces.pendingForTesting.isEmpty)
    }

    func testForgetRemovesWhatAnEarlierRunNoted() async throws {
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.domain: "earlier.example", .path: "/", .name: "t", .value: "1"]))
        await WKWebsiteDataStore.default().httpCookieStore.setCookie(cookie)
        PreloadTraces.delay = 600   // no removal during the run: as if the app ended first
        defer { PreloadTraces.delay = 10 }
        PreloadTraces.noteUnopened([URL(string: "https://www.earlier.example/a")])
        PreloadTraces.relaunchForTesting()
        let file = Predict.directory.appendingPathComponent("traces")
        let noted = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(noted.contains("earlier"), "only hashes on disk")
        XCTAssertTrue(noted.contains(PreloadTraces.hash("earlier.example")))
        let done = expectation(description: "forget")
        PreloadTraces.forget { done.fulfill() }
        await fulfillment(of: [done], timeout: 10)
        let left = await cookies("earlier.example")
        XCTAssertTrue(left.isEmpty, "Forget removes the noted site's data")
    }
}

/// A navigation delegate turning scripts off for file: navigations (as TabWebDelegate does),
/// noting every policy decision WebKit asks for.
private final class FileScriptsOff: NSObject, WKNavigationDelegate {
    let off: Bool
    var asked: [String] = []
    init(off: Bool) { self.off = off }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        asked.append("\(action.request.url?.scheme ?? "nil") type \(action.navigationType.rawValue)")
        if off, action.request.url?.isFileURL == true { preferences.allowsContentJavaScript = false }
        decisionHandler(.allow, preferences)
    }
}
