#if DEBUG
import AppKit
import WebKit

/// Debug-only checks of HTTPS-First (`HTTPSFirst`) and Safari's advanced tracking and fingerprinting
/// protection (`NavigationPrivacy.prepareAdvanced`) in real tabs, against loopback servers.
/// WebKit never upgrades a loopback address, so the upgraded loads go to `localtest.me` (a public
/// DNS name for 127.0.0.1; only the name lookup leaves the Mac). Without DNS those checks are skipped.
///
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO \
///        -KitePasswordStore memory -KitePrivacySelfTest YES
/// Prints "PRIVACY SELFTEST: n passed, m failed" and quits.
@MainActor
enum PrivacySelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KitePrivacySelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        let runner = Runner(app)
        DispatchQueue.main.asyncAfter(deadline: .now() + 150) {
            MainActor.assumeIsolated { runner.finish("timed out") }
        }
        Task { @MainActor in
            await runner.run()
            runner.finish(nil)
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        var passed = 0, failed = 0
        private let saved: [String: Any?]
        private static let keys = ["httpsFirst", "advancedPrivacy", "adBlocking"]

        init(_ app: AppDelegate) {
            self.app = app
            saved = Dictionary(uniqueKeysWithValues: Self.keys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
        }

        func finish(_ reason: String?) {
            for (key, value) in saved {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
            if let reason { print("  FAIL \(reason)"); failed += 1 }
            print("PRIVACY SELFTEST: \(passed) passed, \(failed) failed")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }

        func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name) \(detail())") }
            fflush(stdout)
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func js(_ webView: WKWebView?, _ body: String) async -> String {
            guard let webView else { return "no web view" }
            let value = try? await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
            return value.map { "\($0)" } ?? "nil"
        }

        /// Waits until the tab shows `url` and is done loading; the seconds it took.
        @discardableResult
        func waitFor(_ tab: Tab, _ url: String, timeout: Double = 8) async -> Double {
            let start = Date()
            while Date().timeIntervalSince(start) < timeout {
                await sleep(0.05)
                if tab.webView?.isLoading == false, tab.webView?.url?.absoluteString == url { break }
            }
            return Date().timeIntervalSince(start)
        }

        func resolves(_ host: String) async -> Bool {
            await Task.detached {
                var info: UnsafeMutablePointer<addrinfo>?
                defer { if let info { freeaddrinfo(info) } }
                return getaddrinfo(host, nil, nil, &info) == 0
            }.value
        }

        func run() async {
            guard let controller = app.windows.first else { check(false, "a window"); return }
            rules()
            await httpsFirst(controller.model)
            await advanced(controller.model)
        }

        func rules() {
            let exempt = ["127.0.0.1", "10.0.0.138", "192.168.1.1", "[::1]", "fe80::1", "localhost", "app.localhost", "router", "nas.local",
                          "printer.lan", "box.home.arpa", "svc.internal", "site.test"]
            let missed = exempt.filter { !HTTPSFirst.isExempt(host: $0) }
            check(missed.isEmpty, "HTTPS-First: IP addresses, localhost, single-label and local names are never upgraded", "\(missed)")
            let upgraded = ["example.com", "www.example.co.uk", "textfiles.com", "1password.com"].filter { HTTPSFirst.isExempt(host: $0) }
            check(upgraded.isEmpty, "HTTPS-First: public names are upgraded", "\(upgraded)")
            check(HTTPSFirst.isCandidate(URL(string: "http://example.com/a?b")!, isPrivate: false)
                  && HTTPSFirst.isCandidate(URL(string: "http://example.com:80/")!, isPrivate: false)
                  && !HTTPSFirst.isCandidate(URL(string: "http://example.com:8080/")!, isPrivate: false)
                  && !HTTPSFirst.isCandidate(URL(string: "https://example.com/")!, isPrivate: false),
                  "HTTPS-First: http only, default port only")
            check(SettingsStore.keys.contains("httpsFirst") && SettingsStore.keys.contains("advancedPrivacy"), "settings: both registered")
            check(UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)["httpsFirst"] as? Bool == true
                  && UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)["advancedPrivacy"] as? String == "private",
                  "defaults: HTTPS-First on, advanced protection in private windows")
            // A kite:// page an agent drove never changes what Kite shares or syncs.
            let consent = [ImproveKite.telemetryKey, ImproveKite.legacyUsageKey, ImproveKite.legacyModelsKey, PasswordSync.prefKey, "passkeyRelay"]
            let open = consent.filter { !InternalPages.isSensitive("settings.set", ["key": $0]) }
            check(open.isEmpty && !InternalPages.isSensitive("settings.set", ["key": "showBookmarksBar"]),
                  "agent-driven kite:// pages can't turn on sharing or syncing", "\(open)")
            check(NavigationPrivacy.advancedAvailable, "advanced protection: WebKit has _networkConnectionIntegrityPolicy")
            check(!NavigationPrivacy.advancedApplies(to: URL(string: "kite://settings"), isPrivate: true)
                  && !NavigationPrivacy.advancedApplies(to: URL(string: "file:///tmp/a.html"), isPrivate: true)
                  && NavigationPrivacy.advancedApplies(to: URL(string: "https://example.com/"), isPrivate: true),
                  "advanced protection: web pages only, not Kite's own pages or files")
        }

        // MARK: HTTPS-First

        func httpsFirst(_ model: BrowserModel) async {
            guard #available(macOS 15.2, *) else { print("  skip HTTPS-First (macOS 15.2+)"); return }
            let host = "localtest.me"
            guard await resolves(host) else { print("  skip HTTPS-First end to end (no DNS for \(host))"); return }
            guard let server = try? SelfTestHTTPServer(route: { _ in
                var response = SelfTestHTTPServer.Response()
                response.body = Data("<!doctype html><title>plain</title><p>plain http".utf8)
                return response
            }) else { check(false, "HTTPS-First: loopback server"); return }
            let port = await server.start()
            defer { server.stop(); HTTPSFirst.allowsAnyPortForTesting = false; HTTPSFirst.resetForTesting() }
            HTTPSFirst.allowsAnyPortForTesting = true
            HTTPSFirst.resetForTesting()
            Preferences.shared.httpsFirst = true
            let tab = model.newTab(url: nil, select: true)
            _ = tab.makeWebView()
            func url(_ path: String) -> String { "http://\(host):\(port)\(path)" }

            // A host with no TLS (the connection is closed): WebKit falls back, Kite remembers it.
            tab.load(URL(string: url("/a"))!)
            let first = await waitFor(tab, url("/a"))
            let triedTLS = server.tlsAttempts
            check(triedTLS >= 1 && tab.webView?.url?.absoluteString == url("/a") && server.hits("/a") == 1,
                  "HTTPS-First: an http link is tried over TLS first, then loads over http (\(Int(first * 1000)) ms)",
                  "tls=\(triedTLS) url=\(tab.webView?.url?.absoluteString ?? "nil") hits=\(server.hits("/a"))")
            check(HTTPSFirst.didFallBack(host, isPrivate: false) && !HTTPSFirst.didFallBack(host, isPrivate: true),
                  "HTTPS-First: the fallback is remembered for the session (normal windows only)")
            tab.load(URL(string: url("/b"))!)
            let second = await waitFor(tab, url("/b"))
            check(server.tlsAttempts == triedTLS && server.hits("/b") == 1,
                  "HTTPS-First: the next load goes straight to http (\(Int(second * 1000)) ms)", "tls=\(server.tlsAttempts)")

            // A host whose HTTPS port swallows the handshake: Kite's bound, not WebKit's ~3.9 s.
            HTTPSFirst.resetForTesting()
            server.holdsTLS = true
            let before = server.tlsAttempts
            tab.load(URL(string: url("/c"))!)
            let held = await waitFor(tab, url("/c"), timeout: 10)
            check(server.tlsAttempts > before && tab.webView?.url?.absoluteString == url("/c") && held < HTTPSFirst.bound + 1.0,
                  "HTTPS-First: no TLS answer, http after \(Int(held * 1000)) ms (bound \(Int(HTTPSFirst.bound * 1000)) ms)",
                  "tls=\(server.tlsAttempts - before) url=\(tab.webView?.url?.absoluteString ?? "nil")")
            check(HTTPSFirst.didFallBack(host, isPrivate: false), "HTTPS-First: the bound's fallback is remembered too")
            let backForward = tab.webView?.backForwardList.backList.map(\.url.absoluteString) ?? []
            check(backForward.filter { $0 == url("/c") }.isEmpty, "HTTPS-First: the bound's reload adds no history entry", "\(backForward)")

            // A host seen doing TLS before (a challenge in any tab): a slow answer is not taken for no HTTPS.
            // An upgraded load reusing that connection gets no challenge of its own, so Kite's bound is skipped.
            HTTPSFirst.resetForTesting()
            HTTPSFirst.noteTLS(host: host.uppercased(), isPrivate: false)
            check(HTTPSFirst.hasAnsweredTLS(host, isPrivate: false) && !HTTPSFirst.hasAnsweredTLS(host, isPrivate: true),
                  "HTTPS-First: a TLS challenge in any tab marks the host (normal and private windows apart)")
            let slowStart = Date()
            tab.load(URL(string: url("/c2"))!)
            await sleep(HTTPSFirst.bound + 0.6)
            check(server.hits("/c2") == 0 && tab.webView?.url?.absoluteString != url("/c2"),
                  "HTTPS-First: …and its upgraded load gets no \(Int(HTTPSFirst.bound * 1000)) ms bound (WebKit's own fallback decides)",
                  "hits=\(server.hits("/c2")) after \(Int(Date().timeIntervalSince(slowStart) * 1000)) ms")
            _ = await waitFor(tab, url("/c2"), timeout: 10)
            server.holdsTLS = false

            // Setting off: no TLS attempt at all.
            HTTPSFirst.resetForTesting()
            Preferences.shared.httpsFirst = false
            let off = server.tlsAttempts
            tab.load(URL(string: url("/d"))!)
            await waitFor(tab, url("/d"))
            check(server.tlsAttempts == off && server.hits("/d") == 1, "HTTPS-First off in Settings: plain http", "tls=\(server.tlsAttempts - off)")
            Preferences.shared.httpsFirst = true

            // A loopback address is left alone (WebKit's rule and Kite's).
            let loop = server.tlsAttempts
            tab.load(URL(string: "http://127.0.0.1:\(port)/e")!)
            await waitFor(tab, "http://127.0.0.1:\(port)/e")
            check(server.tlsAttempts == loop && server.hits("/e") == 1, "HTTPS-First: 127.0.0.1 is not upgraded")
            model.close(tab)
        }

        // MARK: Advanced tracking and fingerprinting protection

        func advanced(_ model: BrowserModel) async {
            guard let server = try? SelfTestHTTPServer(route: { path in
                var response = SelfTestHTTPServer.Response()
                if path.hasPrefix("/start") {
                    let target = path.replacingOccurrences(of: "/start", with: "")
                    response.body = Data("<!doctype html><title>start</title><a id=go href='\(target.removingPercentEncoding ?? "")'>go</a>".utf8)
                } else {
                    response.body = Data("<!doctype html><title>land</title><p>land".utf8)
                }
                return response
            }) else { check(false, "advanced: loopback server"); return }
            let port = await server.start()
            defer { server.stop() }
            let site = "127.0.0.1"

            /// What a page sees: whether `screen` reports the available size; the referrer a cross-site link gets.
            func probe(_ tab: Tab, _ tag: String) async -> (screenProtected: Bool, referrer: String) {
                let landing = "http://localhost:\(port)/land-\(tag)"
                let start = "http://\(site):\(port)/start\(landing.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")"
                tab.load(URL(string: start)!)
                await waitFor(tab, start)
                let screen = await js(tab.webView, "return screen.height === screen.availHeight && screen.width === screen.availWidth ? 'same' : 'differs'")
                _ = await js(tab.webView, "document.getElementById('go').click(); return ''")
                await waitFor(tab, landing)
                return (screen == "same", await js(tab.webView, "return document.referrer"))
            }

            let tab = model.newTab(url: nil, select: true)
            _ = tab.makeWebView()
            let privateController = app.openWindow(model: BrowserModel(isPrivate: true))
            let privateTab = privateController.model.newTab(url: nil, select: true)
            _ = privateTab.makeWebView()
            defer { privateController.window?.close(); model.close(tab) }

            Preferences.shared.advancedPrivacy = .privateOnly
            let normal = await probe(tab, "n1"), privately = await probe(privateTab, "p1")
            // `screen` is the observable: the referrer part doesn't show between loopback names (private windows
            // hide a cross-site referrer anyway, and WebKit leaves localhost out of its tracker logic).
            check(!normal.screenProtected && normal.referrer.hasPrefix("http://\(site):\(port)"),
                  "advanced (default): normal windows unchanged", "\(normal)")
            check(privately.screenProtected, "advanced (default): private windows report the available screen size", "\(privately)")

            Preferences.shared.advancedPrivacy = .all
            let all = await probe(tab, "n2")
            check(all.screenProtected, "advanced in all windows: normal windows protected", "\(all)")

            WebEngine.shared.blocker.setEnabled(false, for: site)
            let shieldsOff = await probe(tab, "n3"), shieldsOffPrivate = await probe(privateTab, "p3")
            WebEngine.shared.blocker.setEnabled(true, for: site)
            check(!shieldsOff.screenProtected && !shieldsOffPrivate.screenProtected,
                  "advanced: off on a site with Shields off", "\(shieldsOff) \(shieldsOffPrivate)")

            Preferences.shared.advancedPrivacy = .off
            let off = await probe(privateTab, "p4")
            check(!off.screenProtected, "advanced off: private windows unchanged too", "\(off)")
            Preferences.shared.advancedPrivacy = .privateOnly
        }
    }
}
#endif
