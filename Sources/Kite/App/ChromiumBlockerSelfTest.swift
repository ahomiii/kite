#if DEBUG
import AppKit
import BlockerKit
import WebKit

/// Debug-only checks for ad blocking in Chromium tabs (`ChromiumBlocker`, docs/chromium-engine.md "Ad blocking").
///
/// Full test (needs the Chromium engine installed and Kite started in a Chromium mode), invisibly, own profile:
///   Kite -KiteBackground YES -KiteDataDir "$(mktemp -d)" -restoreSession NO -agentAPIEnabled NO
///        -KitePasswordStore memory -KiteMuteAll YES -engineMode chromium -KiteChromiumBlockerSelfTest YES
/// Prints "CHROMIUM BLOCKER SELFTEST: n passed, m failed" and quits. It checks uBlock Origin's lists against
/// BlockerKit's, then loads a local page with known ad and tracker requests in a hidden Chromium tab and counts
/// what the engine reports blocked, with the site's switch off, with ad blocking off, and the tracking parameters.
/// A profile left with ad blocking or link tracking off (a run stopped mid-way) is first checked to start that way,
/// then switched on. `-KiteChromiumBlockerStopWhileOff YES` kills Kite right after the "ad blocking off" checks, to
/// leave such a profile (`scripts/chromium-test.sh --keep`, then a run on the kept folder).
///
/// Configuration only (any engine mode; what the self-test and `scripts/` checks feed uBlock Origin):
///   Kite … -KiteChromiumBlockerDump <file.json>
/// writes `{"want": <kite.apply argument>, "driver": <ChromiumBlockerScript.driver>, "offDirective": …}` and quits.
@MainActor
enum ChromiumBlockerSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground else { return }
        if let path = LaunchArguments.string("KiteChromiumBlockerDump") {
            Task { @MainActor in
                _ = await until(10) { !ExternalBlocking.localRules().isEmpty }
                // The cookie list's refusals: BlockerKit's download, else ChromiumBlocker's own (started by this call).
                _ = ChromiumBlocker.shared.desiredConfiguration()
                if ExternalBlocking.downloadedList("ublock-cookies") == nil {
                    let file = ChromiumBlocker.cookieListCache.appendingPathComponent("ublock-cookies.txt")
                    _ = await until(30) { FileManager.default.fileExists(atPath: file.path) }
                }
                let dump: [String: Any] = ["want": ChromiumBlocker.shared.desiredConfiguration(),
                                           "driver": ChromiumBlockerScript.driver,
                                           "offDirective": ChromiumBlockerScript.offDirective]
                let data = (try? JSONSerialization.data(withJSONObject: dump, options: [.prettyPrinted, .sortedKeys])) ?? Data()
                let ok = (try? data.write(to: URL(fileURLWithPath: path))) != nil
                print("CHROMIUM BLOCKER DUMP: \(ok ? "written" : "FAILED") \(path)")
                fflush(stdout)
                exit(ok ? 0 : 1)
            }
            return
        }
        guard LaunchArguments.bool("KiteChromiumBlockerSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner()
            await runner.run()
            print("CHROMIUM BLOCKER SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    static func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if condition() { return true }; try? await Task.sleep(for: .milliseconds(50)) }
        return condition()
    }

    /// Hidden test tabs report blocked requests here (the engine checks `respondsToSelector:`).
    final class TabWatcher: NSObject {
        var blocked = 0
        @objc(tab:didBlockRequests:lastURL:)
        func tab(_ tab: AnyObject, didBlockRequests count: Int32, lastURL url: String) { blocked += Int(count) }
    }

    /// The test page's requests: blocked by BlockerKit's lists (and so uBlock Origin's copies), then one that must load.
    nonisolated static let adRequests = [
        "https://ad.doubleclick.net/ddm/ad/kite-test.gif",          // EasyList
        "https://www.google-analytics.com/collect?v=1&kite=1",     // EasyPrivacy
        "https://pagead2.googlesyndication.com/pagead/kite.gif",   // EasyList / uBlock filters
        "https://ad.adverticum.net/kite-test.gif",                 // Hufilter
        "https://adsrvr.org/kite-test.gif",                        // Peter Lowe
    ]

    @MainActor private final class Runner {
        var passed = 0, failed = 0
        let blocker = ChromiumBlocker.shared

        func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name) \(detail())") }
            fflush(stdout)
        }

        func note(_ text: String) { print("  note \(text)"); fflush(stdout) }

        func run() async {
            check(EngineMode.running != .webkit, "Chromium is running", "engine mode \(EngineMode.running)")
            guard EngineMode.running != .webkit else { return }
            check(await until(30) { self.blocker.isConfigured || self.blocker.lastError != nil } && blocker.isConfigured,
                  "uBlock Origin configured", blocker.lastError ?? "timed out")
            guard let pages = await Pages(self) else { return }
            defer { pages.server.stop() }
            // A profile left with ad blocking or link tracking off (a run stopped mid-way): it starts that way.
            let prefs = Preferences.shared
            if !prefs.adBlocking || !prefs.stripTrackingParameters {
                await pages.startedOff()
                prefs.adBlocking = true
                prefs.stripTrackingParameters = true
                await blocker.synced(timeout: 10)
            }
            guard let state = await blocker.state() else { return check(false, "state read") }
            let lists = Set(state["lists"] as? [String] ?? [])
            var expected: Set<String> = ["user-filters"]
            for keys in ChromiumBlocker.stockLists.values { expected.formUnion(keys) }
            if !Preferences.shared.blockCookieBanners { expected.remove("fanboy-cookiemonster") }
            check(expected.isSubset(of: lists), "Kite's stock lists selected", "missing \(expected.subtracting(lists).sorted())")
            let imported = Set(state["imported"] as? [String] ?? [])
            check(imported.contains { $0.contains("brave-firstparty") }, "Brave First Party imported", "\(imported)")
            check(!imported.contains { $0.contains("cname-trackers") } || Preferences.shared.blockCloakedTrackers,
                  "CNAME list only with its setting")
            let extra = lists.subtracting(expected).subtracting(imported)
            check(extra.isEmpty, "no list Kite doesn't use", "\(extra.sorted())")
            check(state["userFiltersTrusted"] as? Bool == true, "user filters trusted (cookie refusals click)")
            check((state["userFilterLines"] as? Int ?? 0) > 150, "Kite's rules in user filters", "\(state["userFilterLines"] ?? 0)")
            check((state["netFilters"] as? Int ?? 0) > 50_000, "filters compiled", "\(state["netFilters"] ?? 0)")
            check(state["off"] as? Bool == false, "not switched off")
            note("lists \(lists.count + imported.count - 1): \(state["entries"] ?? [:])")

            await pages.run()
            counter()
        }

        /// Loads the test page (its ad and tracker requests, then an image of its own) in hidden Chromium tabs.
        @MainActor final class Pages {
            let server: SelfTestHTTPServer
            let base: String
            unowned let runner: Runner
            var blocker: ChromiumBlocker { runner.blocker }
            /// The test page's requests uBlock Origin should block (all but one may be missed: list changes).
            let wanted = ChromiumBlockerSelfTest.adRequests.count - 1

            init?(_ runner: Runner) async {
                self.runner = runner
                let server: SelfTestHTTPServer
                do {
                    server = try SelfTestHTTPServer { path in
                        var response = SelfTestHTTPServer.Response()
                        if path.hasPrefix("/ok.png") {
                            response.type = "image/gif"
                            response.body = Data(base64Encoded: "R0lGODlhAQABAAAAACw=")!
                            return response
                        }
                        let images = (ChromiumBlockerSelfTest.adRequests + ["/ok.png"]).map { "<img src=\"\($0)\">" }.joined()
                        response.body = Data("<!doctype html><title>t</title><div class=\"adsbygoogle\">ad</div>\(images)".utf8)
                        return response
                    }
                } catch {
                    runner.check(false, "test server", "\(error)")
                    return nil
                }
                self.server = server
                base = "http://127.0.0.1:\(await server.start())"
            }

            /// Loads `path` and counts what the engine reports blocked: until `expect` requests (or 6 s), or for 2 s
            /// when nothing should be (the engine reports a page's blocked requests in batches).
            func load(_ path: String, expect: Int) async -> (blocked: Int, query: String) {
                let watcher = TabWatcher()
                guard let tab = ChromiumRuntime.shared.openHiddenTab(base + path) else { return (0, "") }
                ArdiaCore.set(tab, "muted", true)
                ArdiaCore.set(tab, "delegate", watcher)
                let base = base
                _ = await until(10) { tab.loading == false && tab.url?.hasPrefix(base) == true }
                if expect > 0 { _ = await until(6) { watcher.blocked >= expect } } else { try? await Task.sleep(for: .seconds(2)) }
                let blocked = watcher.blocked
                let query = tab.url.flatMap { URL(string: $0)?.query } ?? ""
                ArdiaCore.set(tab, "delegate", nil)
                tab.close?()
                return (blocked, query)
            }

            /// The settings this run started with are in force from the first page (Kite stopped while they were off).
            func startedOff() async {
                let prefs = Preferences.shared
                let ads = prefs.adBlocking, strip = prefs.stripTrackingParameters
                runner.note("started with ad blocking \(ads ? "on" : "off"), link tracking removal \(strip ? "on" : "off")")
                let off = (await blocker.state())?["off"] as? Bool
                runner.check(off == (!ads && !strip), "start: uBlock Origin follows the settings", "off \(off.map(String.init) ?? "?")")
                let page = await load("/page?fbclid=kite&utm_source=kite&id=1", expect: ads ? wanted : 0)
                runner.check(ads ? page.blocked >= wanted : page.blocked == 0, "start: ad blocking \(ads ? "on" : "off") from the first page",
                             "\(page.blocked) blocked")
                runner.check((page.query == "id=1") == strip, "start: tracking parameters \(strip ? "removed" : "kept")", page.query)
            }

            func run() async {
                let first = await load("/page?fbclid=kite&utm_source=kite&id=1", expect: wanted)
                runner.check(first.blocked >= wanted, "ad and tracker requests blocked",
                             "\(first.blocked) of \(ChromiumBlockerSelfTest.adRequests.count)")
                runner.note("blocked \(first.blocked) requests on the test page")
                runner.check(server.hits("/ok.png") > 0, "the page's own image loads")
                runner.check(first.query == "id=1", "tracking parameters removed", first.query)

                ContentBlocker.shared.setEnabled(false, for: "127.0.0.1")
                await blocker.synced()
                let allowed = await load("/page", expect: 0)
                runner.check(allowed.blocked == 0, "site switched off: nothing blocked", "\(allowed.blocked)")
                ContentBlocker.shared.setEnabled(true, for: "127.0.0.1")
                await blocker.synced()

                let prefs = Preferences.shared
                prefs.adBlocking = false
                prefs.stripTrackingParameters = false
                await blocker.synced(timeout: 10)
                let off = await load("/page?fbclid=kite&id=1", expect: 0)
                runner.check(off.blocked == 0, "ad blocking off: nothing blocked", "\(off.blocked)")
                runner.check(off.query == "fbclid=kite&id=1", "link tracking removal off: parameters kept", off.query)
                if LaunchArguments.bool("KiteChromiumBlockerStopWhileOff") {
                    // For the next run's start checks: Kite stops abruptly with everything off.
                    print("CHROMIUM BLOCKER SELFTEST: stopped while off, \(runner.passed) passed, \(runner.failed) failed")
                    fflush(stdout)
                    kill(getpid(), SIGKILL)
                }
                prefs.adBlocking = true
                prefs.stripTrackingParameters = true
                await blocker.synced(timeout: 10)
                let again = await load("/page?fbclid=kite&id=1", expect: wanted)
                runner.check(again.blocked >= wanted, "ad blocking on again", "\(again.blocked)")
                runner.check(again.query == "id=1", "tracking parameters removed again", again.query)
            }
        }

        func counter() {
            let webView = WKWebView(frame: .zero)
            let blocker = ContentBlocker.shared
            let lifetime = blocker.lifetimeBlockedCount
            var reported = -1
            let previous = blocker.onBlockedCountChanged
            blocker.onBlockedCountChanged = { view, count in if view === webView { reported = count } }
            ChromiumBlocker.shared.noteBlocked(tabCount: 3, url: "https://ad.example/", for: webView)
            ChromiumBlocker.shared.noteBlocked(tabCount: 2, url: nil, for: webView)
            check(blocker.blockedCount(for: webView) == 5 && reported == 5, "per-tab count", "\(blocker.blockedCount(for: webView)) / \(reported)")
            check(blocker.lifetimeBlockedCount == lifetime + 5, "lifetime total")
            blocker.resetBlockedCount(for: webView)
            check(blocker.blockedCount(for: webView) == 0, "count reset at a new page")
            blocker.onBlockedCountChanged = previous
        }
    }
}
#endif
