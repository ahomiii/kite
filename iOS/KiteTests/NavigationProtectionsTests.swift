import XCTest
import WebKit
@testable import Kite

/// HTTPS-First (the Mac's HTTPSFirst.swift, shared) and advanced tracking protection on iOS:
/// the rules as unit tests, HTTPS-First end to end against a loopback server.
@MainActor
final class NavigationProtectionsTests: XCTestCase {
    override func tearDown() async throws {
        Preferences.shared.defaults.removeObject(forKey: NavigationProtections.httpsFirstKey)
        Preferences.shared.defaults.removeObject(forKey: AdvancedTrackingProtection.key)
        HTTPSFirst.allowsAnyPortForTesting = false
        HTTPSFirst.resetForTesting()
    }

    // MARK: Defaults and settings

    func testDefaults() {
        Preferences.shared.defaults.removeObject(forKey: NavigationProtections.httpsFirstKey)
        Preferences.shared.defaults.removeObject(forKey: AdvancedTrackingProtection.key)
        XCTAssertTrue(Preferences.shared.httpsFirst, "HTTPS-First on by default")
        XCTAssertEqual(Preferences.shared.advancedPrivacy, .privateBrowsing, "advanced protection in private tabs by default")
    }

    func testSettingsRows() {
        let titles = SettingsRegistry.sections.flatMap { $0.make().rows.map(\.title) }
        XCTAssertTrue(titles.contains("Use HTTPS When Available"))
        XCTAssertTrue(titles.contains("Advanced Tracking Protection"))
    }

    // MARK: HTTPS-First rules

    func testExemptHosts() {
        let exempt = ["localhost", "router", "nas", "192.168.1.1", "10.0.0.5", "[::1]", "fe80::1", "printer.local",
                      "app.localhost", "box.lan", "svc.internal", "host.home.arpa", "site.test", "a.example", "x.invalid", "corp.intranet"]
        XCTAssertEqual(exempt.filter { !HTTPSFirst.isExempt(host: $0) }, [], "never upgraded")
        let upgraded = ["example.com", "www.example.co.uk", "textfiles.com", "1password.com", "info.cern.ch"]
        XCTAssertEqual(upgraded.filter { HTTPSFirst.isExempt(host: $0) }, [], "upgraded")
    }

    func testCandidates() {
        XCTAssertTrue(HTTPSFirst.isCandidate(URL(string: "http://example.com/a?b")!, isPrivate: false))
        XCTAssertTrue(HTTPSFirst.isCandidate(URL(string: "http://example.com:80/")!, isPrivate: false))
        XCTAssertFalse(HTTPSFirst.isCandidate(URL(string: "http://example.com:8080/")!, isPrivate: false), "explicit port")
        XCTAssertFalse(HTTPSFirst.isCandidate(URL(string: "https://example.com/")!, isPrivate: false), "already https: untouched")
        XCTAssertFalse(HTTPSFirst.isCandidate(URL(string: "http://127.0.0.1/")!, isPrivate: false))
        XCTAssertFalse(HTTPSFirst.isCandidate(URL(string: "data:text/html,a")!, isPrivate: false))
    }

    // MARK: HTTPS-First end to end

    /// `localtest.me` resolves to 127.0.0.1 (public DNS); a host that isn't exempt is needed.
    private static let host = "localtest.me"

    private func resolves(_ host: String) async -> Bool {
        await Task.detached {
            var info: UnsafeMutablePointer<addrinfo>?
            defer { if let info { freeaddrinfo(info) } }
            return getaddrinfo(host, nil, nil, &info) == 0
        }.value
    }

    /// Loads `url` in the tab's web view (as a link or a bookmark would) and waits for it to show.
    private func open(_ tab: Tab, _ url: String) async -> TimeInterval {
        tab.webView?.load(URLRequest(url: URL(string: url)!))
        return await waitFor(tab, url)
    }

    private func waitFor(_ tab: Tab, _ url: String, timeout: TimeInterval = 10) async -> TimeInterval {
        let start = Date()
        await TestBrowser.wait(timeout: timeout) { tab.webView.map { !$0.isLoading && $0.url?.absoluteString == url } ?? false }
        return Date().timeIntervalSince(start)
    }

    func testHTTPSFirstEndToEnd() async throws {
        guard #available(iOS 18.2, *) else { throw XCTSkip("iOS 18.2+") }
        guard await resolves(Self.host) else { throw XCTSkip("no DNS for \(Self.host)") }
        let server = try HeaderServer()
        try await server.start()
        defer { server.stop() }
        for path in ["/a", "/b", "/c", "/d", "/e"] { server.html(path, "<!doctype html><title>plain</title><p>plain http") }
        HTTPSFirst.allowsAnyPortForTesting = true
        HTTPSFirst.resetForTesting()
        Preferences.shared.httpsFirst = true
        let tab = try await TestBrowser.openTab()
        defer { TestBrowser.close(tab) }
        func url(_ path: String) -> String { "http://\(Self.host):\(server.port)\(path)" }

        // No TLS on the port (the connection is closed): WebKit falls back, Kite remembers the host.
        // The first resolution of the public name can exceed the normal
        // bound before TLS starts. Test the default timer separately below.
        let bound = HTTPSFirst.bound
        HTTPSFirst.bound = 8
        let first = await open(tab, url("/a"))
        HTTPSFirst.bound = bound
        let tried = server.tlsAttempts
        XCTAssertGreaterThanOrEqual(tried, 1, "tried over TLS first")
        XCTAssertEqual(tab.webView?.url?.absoluteString, url("/a"))
        XCTAssertEqual(server.requestCount("/a"), 1)
        XCTAssertTrue(HTTPSFirst.didFallBack(Self.host, isPrivate: false))
        XCTAssertFalse(HTTPSFirst.didFallBack(Self.host, isPrivate: true), "private tabs keep their own list")
        print("KITE_HTTPS_FIRST fallback_ms=\(Int(first * 1000))")

        // The next load of that host goes straight to http: no second attempt.
        let second = await open(tab, url("/b"))
        XCTAssertEqual(server.tlsAttempts, tried, "no TLS attempt for a remembered host")
        XCTAssertEqual(server.requestCount("/b"), 1)
        print("KITE_HTTPS_FIRST remembered_ms=\(Int(second * 1000))")

        // A port that swallows the handshake: Kite's 1.5 s bound, not WebKit's ~3.9 s.
        HTTPSFirst.resetForTesting()
        server.holdsTLS = true
        let before = server.tlsAttempts
        // Measure the fallback itself, independently of the following DNS lookup.
        let started = Date()
        tab.webView?.load(URLRequest(url: URL(string: url("/c"))!))
        let fellBack = await TestBrowser.wait(timeout: HTTPSFirst.bound + 1.0) {
            HTTPSFirst.didFallBack(Self.host, isPrivate: false)
        }
        let held = Date().timeIntervalSince(started)
        XCTAssertTrue(fellBack)
        _ = await waitFor(tab, url("/c"))
        XCTAssertEqual(server.requestCount("/c"), 1)
        XCTAssertEqual(tab.webView?.isLoading, false)
        XCTAssertGreaterThan(server.tlsAttempts, before)
        XCTAssertEqual(tab.webView?.url?.absoluteString, url("/c"))
        XCTAssertLessThan(held, HTTPSFirst.bound + 1.0, "fallback initiated within the bound plus scheduling allowance")
        XCTAssertTrue(HTTPSFirst.didFallBack(Self.host, isPrivate: false), "the bound's fallback is remembered")
        let back = tab.webView?.backForwardList.backList.map(\.url.absoluteString) ?? []
        XCTAssertFalse(back.contains(url("/c")), "the bound's reload adds no history entry")
        print("KITE_HTTPS_FIRST bound_ms=\(Int(held * 1000))")
        server.holdsTLS = false

        // Setting off: plain http, no attempt.
        HTTPSFirst.resetForTesting()
        Preferences.shared.httpsFirst = false
        let off = server.tlsAttempts
        let plain = await open(tab, url("/d"))
        print("KITE_HTTPS_FIRST off_ms=\(Int(plain * 1000))")
        XCTAssertEqual(server.tlsAttempts, off)
        XCTAssertEqual(server.requestCount("/d"), 1)
        Preferences.shared.httpsFirst = true

        // A loopback address is left alone.
        let loop = server.tlsAttempts
        _ = await open(tab, "http://127.0.0.1:\(server.port)/e")
        XCTAssertEqual(server.tlsAttempts, loop)
        XCTAssertEqual(server.requestCount("/e"), 1)
    }

    // MARK: Advanced tracking protection

    func testAdvancedProtectionAppliesByMode() throws {
        try XCTSkipUnless(AdvancedTrackingProtection.isAvailable, "no _networkConnectionIntegrityPolicy in this WebKit")
        let page = URL(string: "https://example.com/")!
        Preferences.shared.advancedPrivacy = .privateBrowsing
        XCTAssertTrue(AdvancedTrackingProtection.applies(to: page, isPrivate: true))
        XCTAssertFalse(AdvancedTrackingProtection.applies(to: page, isPrivate: false))
        Preferences.shared.advancedPrivacy = .allBrowsing
        XCTAssertTrue(AdvancedTrackingProtection.applies(to: page, isPrivate: false))
        Preferences.shared.advancedPrivacy = .off
        XCTAssertFalse(AdvancedTrackingProtection.applies(to: page, isPrivate: true))
        Preferences.shared.advancedPrivacy = .allBrowsing
        XCTAssertFalse(AdvancedTrackingProtection.applies(to: URL(string: "file:///tmp/a.html"), isPrivate: true), "web pages only")
        XCTAssertFalse(AdvancedTrackingProtection.applies(to: URL(string: "data:text/html,a"), isPrivate: true))
        XCTAssertFalse(AdvancedTrackingProtection.applies(to: nil, isPrivate: true))
    }

    func testAdvancedProtectionOffWhereTheAdBlockerIsOff() throws {
        try XCTSkipUnless(AdvancedTrackingProtection.isAvailable)
        let site = "shields-off-\(UUID().uuidString.prefix(6).lowercased()).example"
        Preferences.shared.advancedPrivacy = .allBrowsing
        let blocker = WebEngine.shared.blocker
        try XCTSkipUnless(blocker.isEnabled(for: site, isPrivate: true), "the ad blocker is off here")
        blocker.setEnabled(false, for: site, persistent: false)
        defer { blocker.setEnabled(true, for: site, persistent: false) }
        // A private tab's choice (session only, nothing written to disk).
        XCTAssertFalse(AdvancedTrackingProtection.applies(to: URL(string: "https://\(site)/")!, isPrivate: true))
        XCTAssertTrue(AdvancedTrackingProtection.applies(to: URL(string: "https://other-\(site)/")!, isPrivate: true))
    }

    func testAdvancedProtectionAddsItsBits() throws {
        try XCTSkipUnless(AdvancedTrackingProtection.isAvailable)
        Preferences.shared.advancedPrivacy = .privateBrowsing
        let page = URL(string: "https://example.com/")!
        let normal = WKWebpagePreferences()
        let before = try XCTUnwrap(AdvancedTrackingProtection.policy(of: normal))
        AdvancedTrackingProtection.prepare(normal, topURL: page, isPrivate: false)
        XCTAssertEqual(AdvancedTrackingProtection.policy(of: normal), before, "normal tabs untouched by default")
        let privately = WKWebpagePreferences()
        AdvancedTrackingProtection.prepare(privately, topURL: page, isPrivate: true)
        let after = try XCTUnwrap(AdvancedTrackingProtection.policy(of: privately))
        XCTAssertEqual(after & AdvancedTrackingProtection.bits, AdvancedTrackingProtection.bits)
        XCTAssertEqual(after & before, before, "the bits WebKit had stay")
    }
}
