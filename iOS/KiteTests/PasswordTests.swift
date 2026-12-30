import XCTest
import WebKit
@testable import Kite

@MainActor
final class PasswordTests: XCTestCase {
    private func origin(_ text: String) -> SiteOrigin { SiteOrigin(string: text)! }

    // MARK: Matching

    func testOrigins() {
        XCTAssertEqual(origin("https://Example.com:443/login").string, "https://example.com")
        XCTAssertEqual(origin("example.com").string, "https://example.com")
        XCTAssertEqual(origin("http://localhost:8080").string, "http://localhost:8080")
        XCTAssertTrue(origin("http://localhost:8080").isSecure)
        XCTAssertFalse(origin("http://example.com").isSecure)
        XCTAssertNil(SiteOrigin(string: "ftp://example.com"))
        XCTAssertNil(SiteOrigin(string: ""))
        XCTAssertEqual(origin("https://www.example.com").display, "example.com")
    }

    func testExactAndRelatedMatches() {
        let saved = origin("https://www.example.com")
        XCTAssertTrue(saved.exactlyMatches(origin("https://example.com")))                // www ignored
        XCTAssertTrue(origin("http://example.com").exactlyMatches(origin("https://example.com")))  // http login on https
        XCTAssertFalse(origin("https://example.com").exactlyMatches(origin("http://example.com"))) // never back to http
        XCTAssertFalse(saved.exactlyMatches(origin("https://example.com:8443")))
        XCTAssertTrue(origin("https://accounts.example.com").isRelated(to: origin("https://mail.example.com")))
        XCTAssertFalse(origin("https://example.com").isRelated(to: origin("https://example.com")), "exact is not related")
        // Private suffixes: different people's sites.
        XCTAssertFalse(origin("https://alice.github.io").isRelated(to: origin("https://evil.github.io")))
        XCTAssertTrue(origin("https://a.example.co.uk").isRelated(to: origin("https://b.example.co.uk")))
        XCTAssertFalse(origin("https://example.co.uk").isRelated(to: origin("https://other.co.uk")))
    }

    // MARK: Store

    private func loaded(_ store: PasswordStore) {
        let done = expectation(description: "loaded")
        store.whenLoaded { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    func testStoreSaveMatchReadDeleteNever() {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = PasswordStore(backend: MemoryBackend(), metaURL: folder.appendingPathComponent("passwords.plist"))
        let exact = Login(origin: origin("https://example.com"), username: "alice")
        let other = Login(origin: origin("https://example.com"), username: "bob")
        let related = Login(origin: origin("https://accounts.example.com"), username: "carol")
        let saved = expectation(description: "saved")
        store.save([(exact, "pw-a"), (other, "pw-b"), (related, "pw-c")]) { ok in XCTAssertTrue(ok); saved.fulfill() }
        wait(for: [saved], timeout: 5)
        store.markUsed(other)
        let matches = store.matches(for: origin("https://www.example.com"))
        XCTAssertEqual(matches.exact.map(\.username), ["bob", "alice"], "most recently used first")
        XCTAssertEqual(matches.related.map(\.username), ["carol"])

        let read = expectation(description: "read")
        store.password(for: exact) { XCTAssertEqual($0, "pw-a"); read.fulfill() }
        wait(for: [read], timeout: 5)

        // Rename: the new login replaces the old one.
        let renamed = Login(origin: origin("https://example.com"), username: "alice2")
        let updated = expectation(description: "renamed")
        store.save([(renamed, "pw-a2")], replacing: exact) { _ in updated.fulfill() }
        wait(for: [updated], timeout: 5)
        XCTAssertEqual(Set(store.logins.map(\.username)), ["alice2", "bob", "carol"])

        let deleted = expectation(description: "deleted")
        store.delete(other) { _ in deleted.fulfill() }
        wait(for: [deleted], timeout: 5)
        XCTAssertFalse(store.logins.contains(other))

        store.setNeverSave("https://nope.example", true)
        XCTAssertTrue(store.isNeverSaved(origin("https://nope.example")))
        store.setNeverSave("https://nope.example", false)
        XCTAssertFalse(store.isNeverSaved(origin("https://nope.example")))
    }

    func testKeychainBackendRoundTrip() throws {
        let backend = KeychainBackend()
        let login = Login(origin: origin("https://kite-unit-test.example"), username: "unit-\(UUID().uuidString)")
        guard backend.write(login, password: "first") else {
            throw XCTSkip("No keychain access in this test host")
        }
        defer { _ = backend.delete(login) }
        XCTAssertEqual(backend.read(login), "first")
        XCTAssertTrue(backend.write(login, password: "second"))
        XCTAssertEqual(backend.read(login), "second")
        XCTAssertTrue(backend.list()?.contains(login) == true)
        XCTAssertTrue(backend.delete(login))
        XCTAssertNil(backend.read(login))
    }

    func testGeneratedPasswords() {
        var seen = Set<String>()
        for _ in 0..<200 {
            let password = PasswordStore.generatePassword()
            XCTAssertEqual(password.count, 20)
            let groups = password.split(separator: "-")
            XCTAssertEqual(groups.map(\.count), [6, 6, 6])
            XCTAssertTrue(password.contains(where: \.isUppercase))
            XCTAssertTrue(password.contains(where: \.isNumber))
            XCTAssertFalse(password.contains { "0O1lI".contains($0) }, "no look-alikes")
            seen.insert(password)
        }
        XCTAssertEqual(seen.count, 200)
    }

    // MARK: Page script (the real script, in an isolated world)

    private final class Recorder: NSObject, WKScriptMessageHandlerWithReply {
        var messages: [[String: Any]] = []
        var onMessage: (([String: Any]) -> Void)?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
            let body = message.body as? [String: Any] ?? [:]
            messages.append(body)
            onMessage?(body)
            replyHandler(body["t"] as? String == "init" ? [:] : nil, nil)
        }
    }

    private func scriptedWebView(capture: Bool) -> (WKWebView, Recorder) {
        let configuration = WKWebViewConfiguration()
        let recorder = Recorder()
        let world = WKContentWorld.world(name: "KiteTest")
        configuration.userContentController.addUserScript(WKUserScript(source: PasswordScript.source(capture: capture, test: false),
                                                                       injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: world))
        configuration.userContentController.addScriptMessageHandler(recorder, contentWorld: world, name: "kitePasswords")
        return (WKWebViewHarness.make(configuration: configuration), recorder)
    }

    private static let loginPage = """
    <form id="f" action="/session"><input id="u" type="email" autocomplete="username">
    <input id="p" type="password" autocomplete="current-password"><input id="otp" type="text" autocomplete="one-time-code">
    <button id="b" type="submit">Sign in</button></form>
    <script>document.getElementById('f').addEventListener('submit', e => e.preventDefault());</script>
    """

    func testScriptReportsLoginFormAndSubmission() async throws {
        let (webView, recorder) = scriptedWebView(capture: true)
        let submitted = expectation(description: "submit")
        recorder.onMessage = { body in if body["t"] as? String == "submit" { submitted.fulfill() } }
        try await WKWebViewHarness.load(Self.loginPage, baseURL: URL(string: "https://login.example/")!, in: webView)
        _ = try await webView.callAsyncJavaScript("""
            document.getElementById('u').value = 'alice@example.com';
            document.getElementById('p').value = 'hunter2-secret';
            document.getElementById('f').requestSubmit();
            """, contentWorld: .page)
        await fulfillment(of: [submitted], timeout: 5)
        let initMessage = try XCTUnwrap(recorder.messages.first { $0["t"] as? String == "init" })
        XCTAssertEqual(initMessage["login"] as? Bool, true)
        let submit = try XCTUnwrap(recorder.messages.first { $0["t"] as? String == "submit" })
        XCTAssertEqual(submit["u"] as? String, "alice@example.com")
        XCTAssertEqual(submit["p"] as? String, "hunter2-secret")
        XCTAssertEqual(submit["n"] as? Bool, false)
        // The page can't see the script.
        let visible = try await webView.callAsyncJavaScript("return typeof window.__kitePw", contentWorld: .page) as? String
        XCTAssertEqual(visible, "undefined")
    }

    func testScriptFillsOnlyItsOwnOrigin() async throws {
        let (webView, _) = scriptedWebView(capture: false)
        try await WKWebViewHarness.load(Self.loginPage, baseURL: URL(string: "https://login.example/")!, in: webView)
        let world = WKContentWorld.world(name: "KiteTest")
        let fill = "return window.__kitePw.fill(o, u, p, 'click')"
        let wrong = try await webView.callAsyncJavaScript(fill, arguments: ["o": "https://evil.example", "u": "x", "p": "y"], contentWorld: world) as? Bool
        XCTAssertEqual(wrong, false)
        let right = try await webView.callAsyncJavaScript(fill, arguments: ["o": "https://login.example", "u": "alice", "p": "s3cret"], contentWorld: world) as? Bool
        XCTAssertEqual(right, true)
        let values = try await webView.callAsyncJavaScript("return [u.value, p.value, otp.value]", contentWorld: .page) as? [String]
        XCTAssertEqual(values, ["alice", "s3cret", ""], "the one-time-code field is never filled")
    }

    func testPrivateScriptNeverReportsSubmissions() async throws {
        let (webView, recorder) = scriptedWebView(capture: false)
        try await WKWebViewHarness.load(Self.loginPage, baseURL: URL(string: "https://login.example/")!, in: webView)
        _ = try await webView.callAsyncJavaScript("""
            u.value = 'alice'; p.value = 'secret-pw'; f.requestSubmit();
            """, contentWorld: .page)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(recorder.messages.contains { $0["t"] as? String == "submit" })
    }
}
