#if DEBUG
import AppKit
import WebKit
import CryptoKit

/// Self-test of the Preloader (owner: preload engine): hidden page loads and their adoption
/// (a new tab page; a live tab, whose back list continues), the safety rules (each must make
/// no request at all), everything a hidden page must not do (each drops it, nothing shows),
/// lifetimes, the budget, the search-results rate limit, tab waking, counters, memory
/// pressure; and it measures how much sooner an opened page is presentable.
///
/// Run invisibly (debug app bundle, own data dir; pages from a loopback server):
///   Kite -KiteBackground YES -KiteDataDir <dir> -KitePasswordStore memory -KitePreloadSelfTest YES
/// Prints "  ok   …" / "  FAIL …" lines, "  time …" measurements and
/// "PRELOAD SELFTEST: n passed, m failed"; exits 0 only when nothing failed. Every default
/// it changes (performance mode, counters) is put back.
@MainActor
enum PreloadSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KitePreloadSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        let defaults = UserDefaults.standard
        let keys = [PerformanceMode.defaultsKey] + Predict.Counter.allCases.map(\.key)
        let saved = keys.map { defaults.object(forKey: $0) }
        let runner = Runner(app)
        let finish = { (reason: String?) in
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
            if let reason { runner.check(false, reason) }
            print("PRELOAD SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 240) { MainActor.assumeIsolated { finish("timed out") } }
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { MainActor.assumeIsolated { finish("terminated") } }
        term.resume()
        Runner.signalSource = term
        Task { @MainActor in
            await runner.run()
            finish(nil)
        }
    }

    @MainActor private final class Runner {
        static var signalSource: DispatchSourceSignal?
        let app: AppDelegate
        var passed = 0, failed = 0
        init(_ app: AppDelegate) { self.app = app }

        var server: SelfTestHTTPServer!
        var port: UInt16 = 0
        var model: BrowserModel!
        var controller: BrowserWindowController!
        var preloader: Preloader { Preloader.shared }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name)") }
            fflush(stdout)
        }

        func note(_ text: String) { print("  time \(text)"); fflush(stdout) }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if condition() { return true }; await sleep(0.02) }
            return condition()
        }

        func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
        func hits(_ path: String) -> Int { server.hits(path) }
        var stats: [String: Int] { Predict.stats }

        /// The hidden page is `path`, fully loaded.
        func hiddenLoaded(_ path: String) async -> Bool {
            await until(5) {
                guard let page = preloader.page, page.url == url(path), let view = page.host.webView else { return false }
                return !view.isLoading && view.url != nil && hits(path) == 1
            }
        }

        func loaded(_ tab: Tab, _ path: String) async -> Bool {
            await until(5) { tab.webView?.url?.path == path && tab.webView?.isLoading == false }
        }

        /// The history row of `path`, if any (the history queue is serial: earlier visits are in).
        func history(_ path: String) async -> HistoryStore.Entry? {
            let wanted = url(path).absoluteString
            return await withCheckedContinuation { done in
                HistoryStore.shared.list(query: path, limit: 20, offset: 0) { rows in
                    done.resume(returning: rows.first { $0.url.absoluteString == wanted })
                }
            }
        }

        /// Seconds until the tab's page is on screen in the window (Tab.whenPresented).
        func presented(_ tab: Tab, since start: Date) async -> Double {
            await withCheckedContinuation { done in tab.whenPresented(timeout: 5) { done.resume() } }
            return Date().timeIntervalSince(start)
        }

        func js(_ webView: WKWebView?, _ script: String) async -> Any? {
            guard let webView else { return nil }
            return await withCheckedContinuation { done in
                webView.evaluateJavaScript(script) { value, _ in done.resume(returning: value) }
            }
        }

        func preload(_ path: String, isSearch: Bool = false, in model: BrowserModel? = nil) {
            preloader.preloadPages([url(path)], in: model ?? self.model, loadFirst: true, isSearch: isSearch)
        }

        func run() async {
            server = try? SelfTestHTTPServer(route: Self.route)
            guard let server else { check(false, "test server"); return }
            port = await server.start()
            defer { server.stop() }
            Preferences.shared.performanceMode = .performance
            let process = ProcessInfo.processInfo
            guard Predict.allowed else {
                check(false, "Predict.allowed in Performance (low power \(process.isLowPowerModeEnabled), thermal \(process.thermalState.rawValue); a constrained or expensive network also stops it)")
                return
            }
            preloader.timings.pageGrace = 0.6
            preloader.timings.tabGrace = 0.6
            preloader.timings.commitGrace = 0.3
            // Every fixture page is on 127.0.0.1: the per-minute limits get their own test (rateLimits).
            preloader.timings.rateLimit = 10_000
            preloader.timings.siteLimit = 10_000
            // http pages load hidden only for a host in history (rule 4): the fixture's host is.
            HistoryStore.shared.recordVisit(url: url("/seed"), title: "seed")
            model = BrowserModel(isPrivate: false)
            controller = app.openWindow(model: model)
            model.newTab(url: nil)
            await sleep(0.3)

            await tabSearch()
            await safeURLs()
            await adoptNewTabPage()
            await adoptLoginPage()
            await presentableTimes()
            await adoptLiveTab()
            await adoptSameSite()
            await neverLoadedPage()
            await otherURLs()
            await lifetimes()
            await safetyRules()
            await nothingReachesTheUser()
            await searchRateLimit()
            await tabWaking()
            await topGuesses()
            await rateLimits()
            await links()
            await speculationRules()
            await newTabPage()
            await budgetAndMode()
            await nothingStaysLoaded()
            await meteredNetwork()
            await memoryPressure()
        }

        nonisolated static func route(_ path: String) -> SelfTestHTTPServer.Response {
            var response = SelfTestHTTPServer.Response()
            func page(_ title: String, script: String = "") -> Data {
                Data("<!doctype html><title>\(title)</title><body style='height:3000px'><h1>\(title)</h1><script>\(script)</script>".utf8)
            }
            let name = String(path.split(separator: "?").first ?? "")
            switch name {
            case "/malm": response.body = page("MALM high bed frame with storage drawers - IKEA")
            case "/a": response.body = page("A", script: "setTimeout(() => document.title = 'A ran', 300)")
            case "/links":
                func link(_ id: String, _ href: String, top: Int, extra: String = "") -> String {
                    "<a id='\(id)' href='\(href)' \(extra) style='position:absolute;left:20px;top:\(top)px;width:200px;height:30px;display:block'>\(id)</a>"
                }
                response.body = Data(("<!doctype html><title>links</title><body style='height:4000px;margin:0'>"
                    + link("same", "/l-same", top: 20) + link("query", "/l-query?id=1", top: 70) + link("other", "/l-other", top: 120)
                    + link("far", "/l-far", top: 3000)
                    + "<input id='field' style='position:absolute;top:170px;left:20px'>"
                    + "<script>sessionStorage.setItem('k', 'v')</script>").utf8)
            case "/l-same", "/l-other":
                response.body = page(name, script: "document.title = 'ss:' + (sessionStorage.getItem('k') || 'none')")
            case "/paged":
                response.body = Data("<!doctype html><title>paged</title><body><p>page 1</p><a rel='next' href='/paged-2'>Next</a>".utf8)
            case "/spa":
                response.body = Data(("<!doctype html><title>spa</title><body style='margin:0'>"
                    + "<a id='route' href='/spa-route' style='position:absolute;left:20px;top:20px;width:200px;height:30px;display:block'>route</a>"
                    + "<a id='after' href='/spa-after' style='position:absolute;left:20px;top:70px;width:200px;height:30px;display:block'>after</a>"
                    + "<script>document.getElementById('route').addEventListener('click', e => { e.preventDefault(); history.pushState({}, '', '/spa-route') })</script>").utf8)
            case "/signin":
                response.body = Data("<!doctype html><title>signin</title><form><input name='user' autocomplete='username'><input type='password' name='pass'><button>Sign in</button></form>".utf8)
            case "/redir-unsafe":
                response.status = "302 Found"
                response.headers["Location"] = "/account/logout"
            case "/redir-safe":
                response.status = "302 Found"
                response.headers["Location"] = "/redir-target"
            case "/js-unsafe": response.body = page("js", script: "location.href = '/cart/checkout'")
            case "/w-download": response.body = page("w-download", script: "location.href = '/download'")
            case "/lat-nothing":
                response.status = "204 No Content"
                response.delay = 0.05
            case "/form":
                response.body = Data("<!doctype html><title>form</title><form method='post' action='/posted'><input name='a' value='1'></form><script>document.forms[0].submit()</script>".utf8)
            case "/alert": response.body = page("alert", script: "alert('hidden')")
            case "/ask": response.body = page("ask", script: "confirm('hidden')")
            case "/geo":
                response.body = page("geo", script: "navigator.geolocation.getCurrentPosition(() => document.title = 'geo: position', e => document.title = 'geo: error ' + e.code)")
            case "/open": response.body = page("open", script: "window.open('/popup')")
            case "/print": response.body = page("print", script: "window.print()")
            case "/auth":
                response.status = "401 Unauthorized"
                response.headers["WWW-Authenticate"] = "Basic realm=\"kite\""
                response.body = page("auth")
            case "/download":
                response.type = "application/octet-stream"
                response.headers["Content-Disposition"] = "attachment; filename=\"preload.bin\""
                response.body = Data(repeating: 7, count: 2048)
            case "/http-500":
                response.status = "500 Internal Server Error"
                response.body = page("error")
            default:
                response.body = page(name)
                if name.hasPrefix("/lat") { response.delay = 0.15 }   // a page over a real network
            }
            return response
        }

        // MARK: Rule 4

        func safeURLs() async {
            check(Preloader.isSafeToPreload(URL(string: "https://example.com/news")!), "https: safe")
            check(Preloader.isSafeToPreload(URL(string: "https://example.com/payments/history")!), "a word that only contains one (payments) is fine")
            for text in ["kite://settings", "file:///etc/hosts", "data:text/html,hi", "javascript:alert(1)", "ftp://example.com/",
                         "http://unvisited.example/", "https://example.com/logout", "https://example.com/account/sign-out",
                         "https://example.com/Log_Out", "https://example.com/api/deleteAccount", "https://example.com/x?action=remove",
                         "https://example.com/checkout", "https://example.com/pay", "https://example.com/search?q=cancel+flight",
                         "https://example.com/unsubscribe?id=1", "https://example.com/confirm", "https://example.com/purchase",
                         "https://example.com/signout"] {
                check(!Preloader.isSafeToPreload(URL(string: text)!), "never preloaded: \(text)")
            }
        }

        // MARK: Case (1)

        func adoptNewTabPage() async {
            let ntp = model.newTab(url: nil)
            let before = stats
            preloader.preloadPages([url("/a"), url("/b"), url("/c")], in: model, loadFirst: true, isSearch: false)
            check(await hiddenLoaded("/a"), "typing: #1 loads in a hidden web view (http, host in history)")
            guard let page = preloader.page, let hidden = page.host.webView else { return }
            check(hidden.window == nil && hidden.superview == nil, "…in no window")
            check(Preloader.isSafeToPreload(url("/seed2")), "http to a host in history: safe once looked up")
            check(hidden.bounds.size == controller.webContainer.bounds.size, "…at the window's page size (\(hidden.bounds.size))")
            check(hits("/b") == 0 && hits("/c") == 0, "#2 and #3 are not loaded (connection only)")
            check(stats["pagesPreloaded"] == (before["pagesPreloaded"] ?? 0) + 1, "counted: pagesPreloaded")
            check(await until(2) { hidden.title == "A ran" }, "a hidden, never shown page finishes loading and runs its timers (\(hidden.title ?? "-"))")
            let windows = app.windows.flatMap(\.model.allTabs)
            check(!windows.contains { $0 === page.host || $0.webView === hidden }, "…in no window's tabs (strip, session, task manager, list_tabs)")
            check(!model.allTabs.contains { $0.record.url == url("/a") }, "…not in the session's records")
            check(await history("/a") == nil, "…not in history before it is opened")
            if hidden.responds(to: NSSelectorFromString("_mediaMutedState")) {
                check((hidden.value(forKey: "_mediaMutedState") as? UInt ?? 0) != 0, "…muted")
            }

            let start = Date()
            controller.open(url("/a"))
            check(ntp.webView === hidden, "opening it (new tab page): the tab takes over the hidden web view")
            check(hits("/a") == 1, "…no second request reached the server")
            check(ntp.url == url("/a") && ntp.committedURL == url("/a") && ntp.displayURL == url("/a"), "…its URL, committed URL and address bar")
            check(ntp.title == "A ran" && !ntp.isLoading && ntp.progress == 1 && !ntp.canGoBack && !ntp.canGoForward, "…title, loading state, progress, back/forward")
            check(controller.webContainer.pageView === hidden, "…on screen in the window")
            check(!(hidden.uiDelegate is PreloaderGuard) && hidden.uiDelegate != nil && hidden.navigationDelegate != nil, "…with the tab's own delegates")
            check(!hidden.configuration.preferences.javaScriptCanOpenWindowsAutomatically, "…popups need a click again")
            if hidden.responds(to: NSSelectorFromString("_mediaMutedState")) {
                let muted = (hidden.value(forKey: "_mediaMutedState") as? UInt ?? 1) != 0
                if Tab.mutesAllPages {
                    check(muted, "…still muted: this run mutes every page (-KiteMuteAll), adoption must not unmute it")
                } else {
                    check(!muted, "…unmuted")
                }
            }
            let focusAdopted = controller.window?.firstResponder === hidden
            let shown = await presented(ntp, since: start)
            check(ntp.hasBeenPresented, "…presented once on screen (\(Int(shown * 1000)) ms)")
            let visit = await history("/a")
            check(visit?.visits == 1 && (visit?.lastVisit ?? .distantPast) >= start.addingTimeInterval(-0.01), "history: exactly one visit, recorded at adoption")
            check(stats["pagesUsed"] == (before["pagesUsed"] ?? 0) + 1, "counted: pagesUsed")
            check(preloader.page == nil, "the engine holds no hidden page any more")
            check(stats["covered"] == (before["covered"] ?? 0) + 1 && stats["navigations"] == (before["navigations"] ?? 0) + 1,
                  "one committed adoption adds one covered navigation")
            check(stats["taken"] == (before["taken"] ?? 0) + 1 && (stats["headStartMS"] ?? 0) > 0,
                  "adoption records the head start and a single readiness sample")

            // The tab goes on as any tab: its observers and delegate are the tab's own.
            ntp.load(url("/a-next"))
            check(await loaded(ntp, "/a-next") && ntp.url == url("/a-next") && ntp.canGoBack, "the adopted tab navigates on (URL, back button follow)")
            check(await until(2) { ntp.title == "/a-next" }, "…title follows")
            check(await history("/a-next") != nil, "…and its next visit is recorded as usual")

            // Focus: a normally loaded page in the same situation.
            let plain = model.newTab(url: nil)
            controller.open(url("/n1"))
            let focusNormal = controller.window?.firstResponder === plain.webView
            check(focusAdopted == focusNormal, "focus: the adopted web view is first responder exactly when a normally loaded one is (\(focusAdopted))")
            _ = await loaded(plain, "/n1")
        }

        /// A saved login is never filled into a hidden page, and is filled on load once a tab adopted it.
        func adoptLoginPage() async {
            guard PasswordStore.shared.isMemory, let origin = SiteOrigin(url: url("/signin")) else {
                note("saved-login checks skipped: they need -KitePasswordStore memory")
                return
            }
            var saved = false
            PasswordStore.shared.whenLoaded { PasswordStore.shared.save([(Login(origin: origin, username: "kite-user"), "s3cret-preload")]) { saved = $0 } }
            guard await until(3, { saved }) else { check(false, "test login saved"); return }
            let field = "document.querySelector('input[type=password]').value"
            // A page loaded normally is filled on load (the baseline this compares with).
            let normal = model.newTab(url: url("/signin?normal=1"))
            _ = await loaded(normal, "/signin")
            var filledNormally = false
            for _ in 0..<30 where !filledNormally {
                await sleep(0.1)
                filledNormally = await js(normal.webView, field) as? String == "s3cret-preload"
            }
            check(filledNormally, "a login page loaded normally is filled on load")
            model.close(normal)
            let tab = model.newTab(url: nil)
            preload("/signin")
            check(await hiddenLoaded("/signin"), "a login page loads hidden")
            let hidden = preloader.page?.host.webView
            await sleep(1.0)   // the password script's first checks (0 and 300 ms) are over
            check(await js(hidden, field) as? String == "", "…and is not filled with the saved login while hidden")
            tab.load(url("/signin"))
            check(tab.webView === hidden && hits("/signin") == 1, "the tab adopts it (no second request)")
            var filled = false
            for _ in 0..<30 where !filled {
                await sleep(0.1)
                filled = await js(tab.webView, field) as? String == "s3cret-preload"
            }
            check(filled, "…and now it is filled on load, like a page loaded normally")
            model.close(tab)
            PasswordStore.shared.delete(Login(origin: origin, username: "kite-user"))
        }

        /// A hidden page whose load ended without a page is not what the tab should show.
        func neverLoadedPage() async {
            let tab = model.newTab(url: nil)
            preload("/lat-nothing")   // answers "204 No Content": the load ends, no page arrives
            let hidden = preloader.page?.host.webView
            let ended = await until(5) { hits("/lat-nothing") == 1 && hidden?.isLoading == false }
            await sleep(0.2)
            let host = preloader.page?.host
            check(ended && hidden != nil && host?.webView === hidden && host?.committedURL == nil,
                  "a hidden load that ended without a page stays unloaded (loading \(String(describing: hidden?.isLoading)), drop \(preloader.lastDrop?.rawValue ?? "-"))")
            tab.load(url("/lat-nothing"))
            check(tab.webView !== hidden && preloader.page == nil && preloader.lastDrop == .failed,
                  "…and is not adopted: the tab asks for the page itself (drop \(preloader.lastDrop?.rawValue ?? "-"))")
            check(await until(5) { hits("/lat-nothing") == 2 }, "…with its own request")
            model.close(tab)
        }

        func presentableTimes() async {
            var with: [Double] = [], without: [Double] = [], startCost: [Double] = []
            for round in 1...3 {
                let plain = model.newTab(url: nil)
                WebEngine.shared.prepareSpareWebView(for: model)   // today's typing warm-up
                await sleep(0.3)
                var start = Date()
                controller.open(url("/lat-plain\(round)"))
                without.append(await presented(plain, since: start))

                let pre = model.newTab(url: nil)
                let callStart = DispatchTime.now().uptimeNanoseconds
                preload("/lat-pre\(round)")
                startCost.append(Double(DispatchTime.now().uptimeNanoseconds - callStart) / 1e6)
                _ = await hiddenLoaded("/lat-pre\(round)")
                start = Date()
                controller.open(url("/lat-pre\(round)"))
                with.append(await presented(pre, since: start))
                check(pre.webView != nil && hits("/lat-pre\(round)") == 1, "round \(round): the preloaded page was adopted")
            }
            func median(_ values: [Double]) -> Int { Int(values.sorted()[values.count / 2] * 1000) }
            note("open → page presentable, 150 ms server latency: without hidden load \(median(without)) ms (\(without.map { Int($0 * 1000) })), with \(median(with)) ms (\(with.map { Int($0 * 1000) }))")
            check(median(with) < median(without), "a preloaded page is presentable sooner")
            note("starting a hidden load on the main thread (preloadPages, a new #1): \(startCost.map { String(format: "%.1f", $0) }) ms")
        }

        // MARK: Case (2)

        /// The bar's guess was another page of the site the user opened: its web view goes on there.
        func adoptSameSite() async {
            let live = model.newTab(url: url("/ss-0"))
            _ = await loaded(live, "/ss-0")
            let before = stats
            preload("/ss-guess")
            check(await hiddenLoaded("/ss-guess"), "same site: the guess loads hidden")
            guard let hidden = preloader.page?.host.webView else { return }
            controller.open(url("/ss-real"))
            check(live.webView === hidden, "another page of that site opened: the tab takes over the guess's web view")
            check(await loaded(live, "/ss-real") && hits("/ss-real") == 1 && hits("/ss-guess") == 1, "…which goes on to the page opened (one request each)")
            check(live.displayURL == url("/ss-real") && live.committedURL == url("/ss-real"), "…address bar (\(live.displayURL?.path ?? "-"))")
            check(hidden.backForwardList.backList.map(\.url) == [url("/ss-0")], "…Back goes to the page before, not to the guess (\(hidden.backForwardList.backList.map(\.url.path)))")
            check(await until(2) { live.title == "/ss-real" }, "…title")
            check(await history("/ss-guess") == nil, "…the guess is never in history")
            check(await until(2) { self.stats["feedback.bar.sameSite"] == (before["feedback.bar.sameSite"] ?? 0) + 1 }, "…counted as a same-site use")
            check(preloader.page == nil, "…and the engine holds nothing")

            // Still loading (no commit yet): the guess is dropped for the page opened, nothing of it stays.
            preload("/lat-ss-slow")
            check(await until(2) { self.preloader.page?.url == self.url("/lat-ss-slow") }, "a slow guess starts loading hidden")
            guard let slow = preloader.page?.host.webView else { return }
            controller.open(url("/ss-real2"))
            check(live.webView === slow, "opened before the guess committed: taken over as well")
            check(await loaded(live, "/ss-real2"), "…and it shows the page opened")
            check(slow.backForwardList.backList.map(\.url) == [url("/ss-0"), url("/ss-real")], "…Back skips the guess (\(slow.backForwardList.backList.map(\.url.path)))")
            check(await history("/lat-ss-slow") == nil, "…which is never in history")

            // A search results page is never taken on to another address of its engine.
            let searchTab = model.newTab(url: nil)
            preload("/ss-search?q=kite", isSearch: true)
            _ = await until(5) { self.preloader.page?.url == self.url("/ss-search?q=kite") && self.preloader.page?.host.webView?.isLoading == false }
            let searchView = preloader.page?.host.webView
            controller.open(url("/ss-elsewhere"))
            check(await loaded(searchTab, "/ss-elsewhere") && searchView != nil && searchTab.webView !== searchView, "a search results page is not taken over by another page of its site")
            preloader.dropAll()
        }

        func adoptLiveTab() async {
            let live = model.newTab(url: url("/lat-p0"))
            _ = await loaded(live, "/lat-p0")
            _ = await js(live.webView, "window.scrollTo(0, 400); 0")
            live.load(url("/lat-p1"))
            _ = await loaded(live, "/lat-p1")
            live.goBack()
            check(await loaded(live, "/lat-p0") && live.canGoForward, "a live tab with a forward list (p0 ← p1)")
            let p0Hits = hits("/lat-p0")
            preload("/p2")
            check(await hiddenLoaded("/p2"), "typing in a live tab's address bar: the page loads hidden")
            guard let hidden = preloader.page?.host.webView, let previous = live.webView else { return }
            check(hidden.backForwardList.backList.map(\.url) == [url("/lat-p0")], "…carrying the tab's back list (_restoreSessionState: available and reliable)")
            controller.open(url("/p2"))
            check(live.webView === hidden && hits("/p2") == 1, "opening it: the live tab takes over the hidden web view, no second request")
            check(live.canGoBack && !live.canGoForward && hidden.backForwardList.backList.map(\.url) == [url("/lat-p0")]
                  && hidden.backForwardList.forwardList.isEmpty, "…Back goes to the previous page, the forward list is gone")
            check(live.displayURL == url("/p2") && live.committedURL == url("/p2") && live.title == "/p2", "…address bar and title (\(live.displayURL?.path ?? "-"), \(live.committedURL?.path ?? "-"), \(live.title))")
            check(await until(1) { self.controller.webContainer.pageView === hidden && previous.superview == nil }, "…the window shows it; the old web view is gone")
            check(previous.navigationDelegate == nil && previous.uiDelegate == nil, "…and detached")
            let start = Date()
            live.goBack()
            check(await loaded(live, "/lat-p0") && live.canGoForward && live.displayURL == url("/lat-p0"), "Back returns to the previous page (forward: the adopted page)")
            let backAdopted = Date().timeIntervalSince(start)
            check(hits("/lat-p0") == p0Hits + 1, "…which reloads (no back/forward cache across web views)")
            let scroll = await js(live.webView, "window.scrollY") as? Double ?? -1
            note("Back after case (2) adoption, 150 ms server latency: \(Int(backAdopted * 1000)) ms (page reloaded), scroll restored to \(Int(scroll)) (was 400)")

            // The same with a normal load: Back comes from the back/forward cache.
            let normal = model.newTab(url: url("/lat-q0"))
            _ = await loaded(normal, "/lat-q0")
            normal.load(url("/lat-q1"))
            _ = await loaded(normal, "/lat-q1")
            let normalStart = Date()
            normal.goBack()
            _ = await loaded(normal, "/lat-q0")
            note("Back after a normal load, 150 ms server latency: \(Int(Date().timeIntervalSince(normalStart) * 1000)) ms (\(hits("/lat-q0") == 1 ? "back/forward cache, no request" : "reloaded"))")

            // Staleness: the tab navigated after the preload started.
            model.select(live)
            normal.discard()
            normal.reload()
            check(await loaded(normal, "/lat-q0") && normal.canGoForward, "reload after sleep keeps forward history")
            preloader.adoptsSameSite = false   // /p3 is on the guess's site: adoptSameSite tests that
            defer { preloader.adoptsSameSite = true }
            preload("/s1")
            check(await hiddenLoaded("/s1"), "stale: a page preloaded for the live tab…")
            let staleView = preloader.page?.host.webView
            live.load(url("/p3"))
            _ = await loaded(live, "/p3")
            controller.open(url("/s1"))
            check(live.webView !== staleView && preloader.lastDrop == .stale && preloader.page == nil,
                  "…is not adopted once the tab navigated meanwhile (dropped)")
            check(await loaded(live, "/s1") && hits("/s1") == 2, "…the tab loads it itself")
        }

        // MARK: Other URLs, lifetimes

        func otherURLs() async {
            let base = "https://example.com/"
            check(Preloader.stateChangingWords.allSatisfy {
                Preloader.changesSomething(URL(string: base + $0.uppercased())!)
            }, "every state-changing word is recognized in ASCII paths")
            check(["signOut", "abc?x=log+off", "lang/%E6%9D%B1%E4%BA%AC/delete", "a?b=%70ay"].allSatisfy {
                Preloader.changesSomething(URL(string: base + $0)!)
            } && !Preloader.changesSomething(URL(string: base + "payments/unsubscribed")!),
                  "preload checks preserve word boundaries, escaped queries and non-ASCII paths")
            // One request, spelled two ways: adopted.
            check(Preloader.sameTarget(URL(string: "https://Example.com")!, URL(string: "https://example.com/")!)
                  && Preloader.sameTarget(URL(string: "https://example.com:443/a?b=1")!, URL(string: "https://example.com/a?b=1")!)
                  && !Preloader.sameTarget(URL(string: "https://example.com/a")!, URL(string: "https://example.com/a/")!)
                  && !Preloader.sameTarget(URL(string: "https://example.com/a?b=1")!, URL(string: "https://example.com/a?b=2")!)
                  && !Preloader.sameTarget(URL(string: "https://example.com/a")!, URL(string: "https://example.com/a#x")!)
                  && !Preloader.sameTarget(URL(string: "http://example.com/")!, URL(string: "https://example.com/")!),
                  "sameTarget: case of scheme and host, an empty path and a default port don't matter; path, query, fragment, scheme do")
            let rootTab = model.newTab(url: nil)
            let bare = URL(string: "http://127.0.0.1:\(port)")!
            preloader.preloadPages([bare], in: model, loadFirst: true, isSearch: false)
            check(await until(5) { self.preloader.page?.host.webView?.isLoading == false && self.hits("/") == 1 }, "a host without a path loads hidden")
            let rootView = preloader.page?.host.webView
            rootTab.load(url("/"))
            check(rootView != nil && rootTab.webView === rootView && hits("/") == 1, "…and opening \"host/\" adopts it (no second request)")

            let tab = model.newTab(url: nil)
            preload("/d1")
            _ = await hiddenLoaded("/d1")
            let hidden = preloader.page?.host.webView
            preloader.adoptsSameSite = false   // every fixture page is on one site (adoptSameSite tests that)
            defer { preloader.adoptsSameSite = true }
            controller.open(url("/d2"))
            let loadedD2 = await loaded(tab, "/d2")
            check(tab.webView !== hidden && loadedD2 && hits("/d2") == 1, "a different URL is not adopted (loads normally)")
            check(preloader.page?.url == url("/d1"), "…and leaves the hidden page alone")

            // Typed in a live tab's bar, opened in a new tab (⌘T, ⌘Enter): the carried list goes.
            preload("/nt")
            _ = await hiddenLoaded("/nt")
            let carried = preloader.page?.host.webView
            check(carried?.backForwardList.backList.isEmpty == false, "a page preloaded from a live tab carries its back list…")
            let fresh = model.newTab(url: url("/nt"))
            check(fresh.webView === carried && hits("/nt") == 1, "…opened in a new tab instead, the new tab takes it over")
            check(!fresh.canGoBack && carried?.backForwardList.backList.isEmpty == true, "…without the other tab's back list")

            // Another window's tab never takes it.
            let other = BrowserModel(isPrivate: false)
            let otherController = app.openWindow(model: other)
            let foreign = other.newTab(url: nil)
            otherController.open(url("/d1"))
            let loadedForeign = await loaded(foreign, "/d1")
            check(foreign.webView !== hidden && loadedForeign && hits("/d1") == 2, "a tab of another window loads it itself")
            otherController.window?.close()

            // An agent's tab in the user's window never takes it.
            preload("/ag")
            _ = await hiddenLoaded("/ag")
            let agentTab = model.newTab(url: nil, select: false)
            agentTab.agentClient = "selftest-agent"
            agentTab.load(url("/ag"))
            let loadedAgent = await loaded(agentTab, "/ag")
            check(agentTab.webView !== preloader.page?.host.webView && loadedAgent && hits("/ag") == 2,
                  "an agent's tab is never given a hidden page")
            model.close(agentTab)
        }

        func lifetimes() async {
            model.newTab(url: nil)
            preload("/r1")
            _ = await hiddenLoaded("/r1")
            let first = preloader.page?.host
            preload("/r2")
            check(first?.webView == nil && preloader.lastDrop == .replaced, "a different #1 drops the previous hidden page")
            check(await hiddenLoaded("/r2"), "…and loads the new one")
            let second = preloader.page?.host
            preload("/r2")
            check(preloader.page?.host === second && hits("/r2") == 1, "the same #1 again keeps it (no new request)")

            preloader.typingEnded(in: model)
            check(preloader.page != nil, "typing ended: the hidden page stays for the grace period…")
            await sleep(preloader.timings.pageGrace + 0.3)
            check(preloader.page == nil && preloader.lastDrop == .unused, "…then it is dropped")

            preload("/g1")
            _ = await hiddenLoaded("/g1")
            preloader.typingEnded(in: model)
            preload("/g1")   // typing again, same guess
            await sleep(preloader.timings.pageGrace + 0.3)
            check(preloader.page?.url == url("/g1"), "typing again within the grace keeps it")
            preloader.dropAll()

            // The bar opened something else: the page goes after the short commit grace, not the 8 s.
            preloader.adoptsSameSite = false   // /c2 is on the guess's site: adoptSameSite tests that
            let tab = model.newTab(url: nil)
            preload("/c1")
            _ = await hiddenLoaded("/c1")
            preloader.typingEnded(in: model)
            preloader.committed(in: model)
            tab.load(url("/c2"))
            let committedAt = Date()
            check(await until(preloader.timings.commitGrace + 1) { self.preloader.page == nil } && preloader.lastDrop == .unused,
                  "a commit that opened another page: the hidden page is dropped after the commit grace")
            note("unused hidden page after a commit that opened another page: dropped after \(Int(Date().timeIntervalSince(committedAt) * 1000)) ms (commit grace \(Int(preloader.timings.commitGrace * 1000)) ms; a closed bar: \(Int(preloader.timings.pageGrace * 1000)) ms)")
            preloader.adoptsSameSite = true
            // …and the right page is still adopted after a commit.
            let next = model.newTab(url: nil)
            preload("/c3")
            _ = await hiddenLoaded("/c3")
            let hidden = preloader.page?.host.webView
            preloader.typingEnded(in: model)
            preloader.committed(in: model)
            next.load(url("/c3"))
            check(hidden != nil && next.webView === hidden && hits("/c3") == 1, "a commit that opens the hidden page: adopted (no second request)")
            await sleep(preloader.timings.commitGrace + 0.2)
            check(next.webView === hidden && next.isLive, "…and the commit grace does not touch the adopted page")
        }

        // MARK: Rules 1–4: no request at all

        func safetyRules() async {
            func noRequest(_ path: String, _ name: String, _ body: () -> Void) async {
                body()
                await sleep(1)
                check(hits(path) == 0 && preloader.page == nil, "\(name): no request at all")
            }
            model.newTab(url: nil)
            let privateModel = BrowserModel(isPrivate: true)
            await noRequest("/x-private", "a private window") { preload("/x-private", in: privateModel) }
            let agentModel = BrowserModel(isPrivate: false)
            let agentController = app.openWindow(model: agentModel, hidden: true)   // an agent's off-screen window
            agentModel.newTab(url: nil)
            await noRequest("/x-agent", "an agent's window") { preload("/x-agent", in: agentModel) }
            agentController.window?.close()
            for text in ["kite://settings", "file:///etc/hosts", "data:text/html,hidden", "javascript:alert(1)"] {
                preloader.preloadPages([URL(string: text)!], in: model, loadFirst: true, isSearch: false)
                check(preloader.page == nil, "\(text): nothing loads")
            }
            await noRequest("/account/logout", "a URL that changes something (logout)") { preload("/account/logout") }
            await noRequest("/x-unvisited", "http to a host not in history") {
                preloader.preloadPages([URL(string: "http://localhost:\(port)/x-unvisited")!], in: model, loadFirst: true, isSearch: false)
            }
            await noRequest("/x-nofirst", "loadFirst false") {
                preloader.preloadPages([url("/x-nofirst")], in: model, loadFirst: false, isSearch: false)
            }
            Preferences.shared.performanceMode = .efficiency
            await noRequest("/x-efficiency", "Efficiency mode") { preload("/x-efficiency") }
            Preferences.shared.performanceMode = .performance
        }

        // MARK: Rule 5

        func nothingReachesTheUser() async {
            model.newTab(url: nil)
            let cases: [(String, Preloader.DropReason, String)] = [
                ("/alert", .dialog, "alert()"), ("/ask", .dialog, "confirm()"),
                ("/open", .window, "window.open"), ("/auth", .signIn, "HTTP 401 sign-in"), ("/download", .download, "a download"),
                ("/print", .print, "window.print()"),
            ]
            // Rule 4 holds for where a hidden page goes, not only where it starts.
            for (path, target, name) in [("/redir-unsafe", "/account/logout", "a redirect"), ("/js-unsafe", "/cart/checkout", "a script")] {
                preload(path)
                let dropped = await until(5) { preloader.page == nil && hits(path) >= 1 }
                await sleep(0.3)
                check(dropped && preloader.lastDrop == .unsafe && hits(target) == 0,
                      "a hidden page taken to a URL that changes something by \(name) is dropped before the request (\(preloader.lastDrop?.rawValue ?? "-"))")
            }
            preload("/redir-safe")
            check(await until(5) { preloader.page?.host.webView?.url == url("/redir-target") && preloader.page?.host.webView?.isLoading == false },
                  "a redirect to a safe URL is followed")
            preloader.dropAll()
            for (text, expected) in [("https://www.google.com/search?q=kite", true), ("https://duckduckgo.com/?q=kite", true),
                                     ("https://example.com/search?query=x", false), ("https://search.example.org/?q=x", false),
                                     ("https://example.com/article?q=1", false), ("https://www.google.com/maps", false)] {
                check(Preloader.isSearchResults(URL(string: text)!) == expected, "search results page \(expected ? "" : "not ")recognised: \(text)")
            }
            let results = URL(string: "https://www.google.com/search?q=kite")!
            for (text, page, expected) in [("https://www.google.com/goto?url=CAESwwEBxCJF_pay-reset", results, true), ("https://www.google.com/url?q=https://example.com/", results, true),
                                           ("https://www.google.com/goto", results, false), ("https://www.google.com/search?q=other", results, false),
                                           ("https://evil.example/goto?url=x", results, false), ("https://example.com/", results, true),
                                           ("https://www.google.com/goto?url=x", URL(string: "https://example.com/")!, false)] {
                check(Preloader.hoverLoads(URL(string: text)!, from: page) == expected, "hovering \(expected ? "loads" : "doesn't load") \(text) from \(page.host ?? "")")
            }
            for (path, reason, name) in cases {
                let downloads = DownloadManager.shared.items.count
                let windows = app.windows.count
                let tabs = model.allTabs.count
                preload(path)
                let dropped = await until(5) { preloader.page == nil && hits(path) >= 1 }
                check(dropped && preloader.lastDrop == reason, "a hidden page that tries \(name) is dropped (\(preloader.lastDrop?.rawValue ?? "-"))")
                await sleep(0.2)
                check(controller.window?.attachedSheet == nil && NSApp.modalWindow == nil && DownloadManager.shared.items.count == downloads
                      && app.windows.count == windows && model.allTabs.count == tabs && hits("/popup") == 0,
                      "…nothing shown: no sheet, panel, download, window or tab")
            }
            // Location (like camera and microphone): WebKit holds the request of a page that is
            // not visible until it is, so a hidden page never gets as far as asking.
            preload("/geo")
            check(await hiddenLoaded("/geo"), "a hidden page asking for the location…")
            await sleep(1.5)
            check(preloader.page?.url == url("/geo") && preloader.page?.host.webView?.title == "geo" && controller.window?.attachedSheet == nil,
                  "…gets no answer and shows nothing while hidden (\(preloader.page?.host.webView?.title ?? "dropped"))")
            preloader.dropAll()
        }

        // MARK: Rule 8

        /// Search guesses learn apart from the bar's pages (SlotKind.barSearch): the unused ones of
        /// earlier checks would hold back the ones these checks need loaded.
        func freshSearchOutcomes() {
            SlotAllocator.shared.resetOutcomesForTesting(.barSearch)
        }

        func searchRateLimit() async {
            model.newTab(url: nil)
            preloader.resetSearchLimitForTesting()
            freshSearchOutcomes()
            let limit = preloader.timings.searchLimit
            var loadedCount = 0
            for index in 1...limit {
                freshSearchOutcomes()   // each replaced one counts as unused: here only the rate limit may stop them
                preload("/search?q=n\(index)", isSearch: true)
                if await until(3, { hits("/search?q=n\(index)") == 1 }) { loadedCount += 1 }
            }
            check(loadedCount == limit, "\(limit) search results pages in a minute load hidden")
            preload("/search?q=n\(limit + 1)", isSearch: true)
            await sleep(1)
            check(hits("/search?q=n\(limit + 1)") == 0, "the next one doesn't (rule 8)")
            preload("/after-search")
            check(await hiddenLoaded("/after-search"), "…while other pages still do")
            preloader.dropAll()
        }

        // MARK: Tabs

        func tabSearch() async {
            let page = model.newTab(url: url("/indexed"))
            // A finished page leaves its text; the model is not touched before someone searches.
            check(await until(5) { page.searchDescription == "/indexed" } && page.searchVector == nil, "a finished page keeps its text for tab search, no vector")
            check(await !TabSearch.testIsMapped, "page loads don't load the tab search model")
            // Many pages without a vector: made together at a page load, so a search never has to wait for them.
            let many = (0..<50).map { Tab(url: url("/pending-\($0)"), title: "Pending page \($0)") }
            for tab in many { tab.searchDescription = "Waiting"; model.insert(tab, select: false) }
            page.reload()
            check(await until(5) { many.allSatisfy { $0.searchVector?.count == 384 } }, "many pending pages get their vectors without a search")
            check(await until(5) { page.searchVector != nil && page.searchDescription == "/indexed" } && many.allSatisfy { !$0.isLive }, "…with the page that finished, and none wakes")
            for tab in many { model.close(tab) }
            model.close(page)
            let front = model.selectedTab
            // Cosines of the ONNX model the weights come from (ONNX Runtime 1.22, arm64). Its own versions differ by up to 0.02.
            let long = "Symptoms of iron deficiency - Mayo Clinic. www.mayoclinic.org. " + String(repeating:
                "Fatigue, weakness, pale skin, chest pain, fast heartbeat and cold hands are signs the body lacks iron. ", count: 8)
            for (a, b, expected) in [
                ("music for studying", "Spotify Deep Focus instrumental playlist. open.spotify.com", Float(0.6641)),
                ("arvizturo tukorfurogep kepek", "Árvíztűrő tükörfúrógép – képek. example.hu", 0.8986),
                ("weather in tokyo 天気", "東京の天気 - Yahoo!天気. weather.yahoo.co.jp", 0.7669),
                ("hotels in porto", "Spotify Deep Focus instrumental playlist. open.spotify.com", 0.4087),
                ("tired all the time", long, 0.5954),
            ] {
                let found = await TabSearch.testSimilarity(a, b) ?? 0
                check(abs(found - expected) < 0.025, "the embeddings match the original model's: \(a) (\(found), \(expected))")
            }
            let bed = Tab(url: url("/malm"), title: "MALM high bed frame with storage drawers - IKEA")
            let sofa = Tab(url: url("/kivik"), title: "KIVIK green sofa - IKEA")
            let music = Tab(url: url("/music"), title: "Spotify Deep Focus instrumental playlist")
            let tabs = [sofa, music, bed]
            for tab in tabs { model.insert(tab, select: false) }
            let ranked = await TabSearch.rank("music for studying", tabs: tabs)
            check(ranked.first?.tab === music && music.searchVector?.count == 384, "BGE finds a sleeping tab by meaning")
            let compound = await TabSearch.rank("bedframe", tabs: tabs)
            check(compound.first?.tab === bed && compound.first?.direct == true, "bedframe matches bed frame")
            check(tabs.allSatisfy { !$0.isLive }, "indexing never wakes tabs")
            let restored = Tab(record: bed.recordSnapshot(refreshAll: false))
            check(restored.searchVector != nil && restored.searchVector == bed.searchVector, "session keeps the embedding")
            bed.searchDescription = "Storage under the bed"
            check(Tab(record: bed.recordSnapshot(refreshAll: false)).searchDescription == bed.searchDescription, "session keeps the page's text")
            let privateTab = Tab(url: bed.url, title: bed.title, isPrivate: true)
            privateTab.searchVector = bed.searchVector
            privateTab.searchDescription = bed.searchDescription
            let privateRecord = privateTab.recordSnapshot(refreshAll: false)
            check(privateRecord.bgeSmallV1 == nil && privateRecord.searchDescription == nil, "private vectors and texts stay in memory")
            await TabSearch.testSetIdle(.milliseconds(50))
            _ = await TabSearch.rank("bedframe", tabs: tabs)
            await sleep(0.5)
            check(await !TabSearch.testIsMapped, "the model is released after a search")
            await TabSearch.testSetIdle(.seconds(30))
            let panel = TabSearchPanel.shared
            panel.show(controller: controller, anchor: nil)
            panel.testQuery("bed ikea")
            check(Preloader.isWoken(bed), "tab search wakes the clear match immediately with zero delay")
            check(!sofa.isLive && !music.isLive && model.selectedTab === front, "other results stay asleep")
            let warmed = bed.webView
            preloader.pointerPredictionChanged(in: model, keeping: sofa)
            preloader.pointerLeft(in: model)
            await sleep(preloader.timings.tabGrace + 0.1)
            check(Preloader.isWoken(bed) && bed.webView === warmed, "search keeps its web view through pointer changes")
            panel.testQuery("bed ikea malm")
            await sleep(0.1)
            check(bed.webView === warmed && Preloader.isWoken(bed), "refining the same match keeps its web view")
            panel.testDismiss()
            check(!bed.isLive, "dismissing search releases the speculative wake immediately")
            // Multiple similar matches (small margin) still wake #1, and hover/arrow immediately swaps wakes.
            panel.show(controller: controller, anchor: nil)
            panel.testQuery("ikea")
            check(Preloader.isWoken(bed) != Preloader.isWoken(sofa), "similar matches still wake the top result")
            let firstWoken = Preloader.isWoken(bed) ? bed : sofa
            let secondResult = firstWoken === bed ? sofa : bed
            panel.testHover(1)
            check(Preloader.isWoken(secondResult) && !firstWoken.isLive, "hovering another result wakes it and drops the old one immediately")
            panel.testMoveSelection(1)
            panel.testMoveSelection(-1)
            check(Preloader.isWoken(firstWoken) && !secondResult.isLive, "arrow navigation wakes the selected result and drops the prior wake")
            panel.testDismiss()
            check(!firstWoken.isLive && !secondResult.isLive, "dismissing releases arrow/hover wakes immediately")
            // Stale pointer wakes at maxWoken capacity never block Tab Search.
            preloader.preloadTabs([sofa], in: model, wakeFirst: true, probability: 0.9)
            preloader.preloadTabs([music], in: model, wakeFirst: true, probability: 0.9)
            check(Preloader.isWoken(sofa) && Preloader.isWoken(music), "two stale pointer wakes fill maxWoken")
            panel.show(controller: controller, anchor: nil)
            panel.testQuery("bed ikea")
            check(Preloader.isWoken(bed), "tab search evicts a stale pointer wake to wake its match")
            let ready = bed.webView
            panel.testActivate()
            check(model.selectedTab === bed && bed.webView === ready && !Preloader.isWoken(bed), "opening the result uses the preloaded web view")
            preloader.dropAll()
            // Recently closed tab preloads on hover and drops immediately on dismiss.
            let closedTab = Tab(url: url("/closed-item"), title: "Quantum telescope blueprint")
            model.insert(closedTab, select: false)
            model.close(closedTab)
            panel.show(controller: controller, anchor: nil)
            panel.testQuery("quantum telescope")
            panel.testHover(0)
            check(await until(2) { self.preloader.page?.url == self.url("/closed-item") }, "hovering a recently closed result preloads its URL")
            panel.testDismiss()
            check(preloader.page == nil, "dismissing search drops unused closed-tab preload immediately")
            if let front { model.select(front) }
            panel.show(controller: controller, anchor: nil)
            panel.testQuery("sofa")
            panel.testQuery("bed ikea", submit: true)
            check(await until(2) { model.selectedTab === bed }, "immediate Return uses the latest query")
            panel.testDismiss()
            if let front { model.select(front) }
            for tab in tabs { model.close(tab) }
        }

        func tabWaking() async {
            let front = model.newTab(url: nil)
            let size = controller.webContainer.bounds.size
            let w1 = model.newTab(url: url("/w1"), select: false)   // sleeping, as restored
            let w2 = model.newTab(url: url("/w2a"), select: false)
            w2.loadInBackground(size: size)
            _ = await loaded(w2, "/w2a")
            w2.load(url("/w2"))
            _ = await loaded(w2, "/w2")
            w2.discard()
            check(!w2.isLive && w2.interactionState != nil, "a sleeping tab with a back list (w2a ← w2)")
            let w3 = model.newTab(url: url("/w3"), select: false)
            let before = stats
            await sleep(0.05)
            let wakeStart = Date()

            preloader.preloadTabs([w1, w2, w3], in: model, wakeFirst: true)
            check(w1.isLive && preloader.woken === w1, "the pointer heads to the tabs: #1 wakes")
            check(await loaded(w1, "/w1") && hits("/w1") == 1, "…and loads in the background")
            check(!w2.isLive && !w3.isLive && hits("/w3") == 0, "#2 and #3 stay asleep (process + connection only)")
            check(model.selectedTab === front, "…nothing is selected")
            check(stats["tabsPreloaded"] == (before["tabsPreloaded"] ?? 0) + 1, "counted: tabsPreloaded")
            await sleep(0.3)
            check(await history("/w1") == nil, "a woken tab's load is no visit: not in history")
            check(w1.lastActive < wakeStart, "…and no use of the tab (last active unchanged)")
            preloader.pointerLeft(in: model)
            await sleep(preloader.timings.tabGrace * 0.6)
            Preloader.pointerEntered(w1)   // the pointer is back on it and stays
            preloader.preloadTabs([w1, w2, w3], in: model, wakeFirst: true)   // …and the predictor still names it
            await sleep(preloader.timings.tabGrace * 0.7)
            check(w1.isLive && preloader.woken === w1, "the pointer came back to the woken tab: it stays awake past the grace period")
            model.select(w1)
            check(stats["tabsUsed"] == (before["tabsUsed"] ?? 0) + 1 && preloader.woken == nil, "selecting it: counted as used")
            check((await history("/w1"))?.visits == 1, "…and now the visit is recorded")
            preloader.pointerLeft(in: model)
            await sleep(preloader.timings.tabGrace + 0.3)
            check(w1.isLive, "…and it stays awake")
            model.select(front)

            preloader.preloadTabs([w2], in: model, wakeFirst: true)
            check(await loaded(w2, "/w2") && w2.webView?.backForwardList.backList.last?.url == url("/w2a"), "a woken tab restores its back list")
            preloader.pointerLeft(in: model)
            check(w2.isLive, "the pointer went elsewhere: awake during the grace period…")
            await sleep(preloader.timings.tabGrace + 0.3)
            check(!w2.isLive && w2.interactionState != nil, "…then asleep again, its state kept")
            model.select(w2)
            check(await loaded(w2, "/w2") && w2.webView?.backForwardList.backList.last?.url == url("/w2a"), "…and selecting it later brings it back with its history")
            model.select(front)

            preloader.preloadTabs([w3], in: model, wakeFirst: true)
            check(w3.isLive, "wake w3")
            await sleep(0.05)
            let w4 = model.newTab(url: url("/w4"), select: false)
            preloader.preloadTabs([w4], in: model, wakeFirst: true)
            check(w4.isLive && w3.isLive && preloader.wokenAll.count == 2, "a second woken tab: both stay awake (at most \(preloader.timings.maxWoken))")
            await sleep(0.05)
            let w5 = model.newTab(url: url("/w5"), select: false)
            preloader.preloadTabs([w5], in: model, wakeFirst: true, probability: 0.3)
            check(!w5.isLive && w4.isLive && w3.isLive, "a third wake at 30% keeps both existing tabs")
            preloader.pointerPredictionChanged(in: model, keeping: w4)
            check(w3.isLive && w4.isLive, "a changed prediction leaves time for the click")
            await sleep(preloader.timings.tabGrace + 0.1)
            check(!w3.isLive && w3.interactionState != nil && w4.isLive, "a superseded tab sleeps with its state kept")
            preloader.preloadTabs([w5], in: model, wakeFirst: true, probability: 0.3)
            check(w5.isLive && w4.isLive, "the next wake can use the freed slot immediately")
            preloader.dropAll()

            // A woken tab the user moves to another window is theirs: not put to sleep, its visit recorded.
            preloader.dropAll()
            let moved = model.newTab(url: url("/w-moved"), select: false)
            preloader.preloadTabs([moved], in: model, wakeFirst: true)
            check(await loaded(moved, "/w-moved") && Preloader.isWoken(moved), "wake a tab…")
            await sleep(0.3)
            let other = BrowserModel(isPrivate: false)
            model.release(moved)
            other.insert(moved, select: false)
            check(!Preloader.isWoken(moved) && preloader.woken == nil, "…moved to another window: no longer \"woken\"")
            check((await history("/w-moved"))?.visits == 1, "…its visit is recorded then")
            await sleep(preloader.timings.tabGrace + 0.3)
            check(moved.isLive, "…and it is not put to sleep")
            moved.discard()

            // A woken tab put to sleep by something else can wake again.
            let again = model.newTab(url: url("/w-again"), select: false)
            preloader.preloadTabs([again], in: model, wakeFirst: true)
            check(await loaded(again, "/w-again"), "wake a tab…")
            again.discard()
            preloader.preloadTabs([again], in: model, wakeFirst: true)
            check(again.isLive && preloader.woken === again, "…that was put to sleep meanwhile: the next prediction wakes it again")
            // The pointer goes straight from another tab onto the woken one and stays: it stays awake.
            _ = await loaded(again, "/w-again")
            Preconnect.hoverTab(moved, in: model)
            Preconnect.hoverTab(again, in: model)
            await sleep(preloader.timings.tabGrace + 0.4)
            check(again.isLive && preloader.woken === again, "the pointer moves from a neighbour straight onto the woken tab: awake past the grace period")
            Preconnect.hoverTab(nil, in: nil)
            preloader.dropAll()
            // Waking a tab whose URL the hidden page has: the tab loads itself, the hidden page is not "opened".
            let front2 = model.newTab(url: nil)
            let used = stats["pagesUsed"] ?? 0
            preload("/w-same")
            _ = await hiddenLoaded("/w-same")
            let same = model.newTab(url: url("/w-same"), select: false)
            preloader.preloadTabs([same], in: model, wakeFirst: true)
            check(same.isLive && preloader.page != nil && stats["pagesUsed"] == used && same.webView !== preloader.page?.host.webView,
                  "waking a tab with the hidden page's URL does not adopt the hidden page")
            preloader.dropAll()
            model.close(same)
            model.close(front2)

            // The tab named first may not wake (rule 4): its neighbour does not wake in its place.
            let refused = model.newTab(url: url("/account/delete"), select: false)
            let neighbour = model.newTab(url: url("/w-neighbour"), select: false)
            preloader.preloadTabs([refused, neighbour], in: model, wakeFirst: true)
            await sleep(0.3)
            check(!refused.isLive && !neighbour.isLive && hits("/w-neighbour") == 0 && hits("/account/delete") == 0,
                  "the tab named first may not wake: nothing wakes instead of it")
            model.close(refused)
            model.close(neighbour)
            // The answer to a submitted form is never loaded again ahead of time.
            let form = model.newTab(url: url("/form"), select: false)
            form.loadInBackground(size: size)
            check(await loaded(form, "/posted") && form.showsFormResult, "a page that answers a submitted form is known as one")
            form.discard()
            preloader.preloadTabs([form], in: model, wakeFirst: true)
            await sleep(0.3)
            check(!form.isLive && hits("/posted") == 1, "…and is not woken ahead of time (the form would be sent again)")
            model.close(form)
            let plain = model.newTab(url: url("/w-plain"), select: false)
            plain.loadInBackground(size: size)
            check(await loaded(plain, "/w-plain") && !plain.showsFormResult, "a page loaded with GET is not")
            model.close(plain)

            let downloads = DownloadManager.shared.items.count
            let wd = model.newTab(url: url("/w-download"), select: false)
            preloader.preloadTabs([wd], in: model, wakeFirst: true)
            let slept = await until(5) { hits("/download") >= 1 && !wd.isLive }
            check(slept && DownloadManager.shared.items.count == downloads, "a woken tab that starts a download: no download, asleep again")
            model.close(wd)

            let privateModel = BrowserModel(isPrivate: true)
            let privateTab = privateModel.newTab(url: url("/w-private"), select: false)
            preloader.preloadTabs([privateTab], in: privateModel, wakeFirst: true)
            let agentTab = model.newTab(url: url("/w-agent"), select: false)
            agentTab.agentClient = "selftest-agent"
            preloader.preloadTabs([agentTab], in: model, wakeFirst: true)
            let kiteTab = model.newTab(url: URL(string: "kite://settings")!, select: false)
            preloader.preloadTabs([kiteTab], in: model, wakeFirst: true)
            await sleep(0.5)
            check(!privateTab.isLive && !agentTab.isLive && !kiteTab.isLive && hits("/w-private") == 0 && hits("/w-agent") == 0,
                  "never woken: a private tab, an agent's tab, a kite:// tab")
            model.close(agentTab)
            model.close(kiteTab)
            preloader.dropAll()
        }


        // MARK: Typing: the top guesses

        func topGuesses() async {
            model.newTab(url: nil)
            preloader.resetSearchLimitForTesting()
            let urls = ["/t1", "/t2", "/t3", "/t4", "/t5"].map(url)
            preloader.preloadPages(urls, in: model, load: [true, true, true, false, false], probabilities: [0.65, 0.15, 0.08, 0.05, 0.02])
            check(preloader.pages.map(\.url) == [urls[0]], "only the strong bar guess gets a web view")
            preloader.preloadPages(urls, in: model, load: [true, true, true, false, false])
            check(preloader.pages.count == 3, "typing: all qualifying guesses start in this event")
            check(await until(2) { self.hits("/t1") == 1 && self.hits("/t2") == 1 && self.hits("/t3") == 1 },
                  "all three guesses reach the server once")
            await sleep(0.3)
            check(hits("/t4") == 0 && hits("/t5") == 0, "…#4 and #5 get a connection only")
            check(preloader.pages.filter { $0.kind == .bar }.count == 3, "three hidden pages for the bar")
            let t2 = preloader.pages.first { $0.url == url("/t2") }?.host
            // More typing: a new list. What is not in it goes at once, what is stays.
            preloader.preloadPages([url("/t2"), url("/t6")], in: model, load: [true, true])
            check(preloader.pages.first { $0.url == url("/t1") } == nil && preloader.pages.first { $0.url == url("/t3") } == nil
                  && preloader.lastDrop == .replaced, "typing on: the guesses no longer listed go at once")
            check(preloader.pages.first { $0.url == url("/t2") }?.host === t2 && hits("/t2") == 1, "…a guess still listed stays (no new request)")
            check(await until(2) { self.hits("/t6") == 1 }, "…and the new guess loads")
            // A list that loads nothing (new text): every typing page goes.
            preloader.preloadPages([url("/t7")], in: model, load: [false])
            check(!preloader.pages.contains { $0.kind == .bar }, "new text whose guesses load nothing: the old pages go all the same")
            // One search results page among the guesses.
            freshSearchOutcomes()
            preloader.preloadPages([url("/search?q=s1"), url("/search?q=s2"), url("/t8")], in: model, load: [true, true, true],
                                   searches: [true, true, false])
            await sleep(0.6)
            check(hits("/search?q=s1") == 1 && hits("/search?q=s2") == 0 && hits("/t8") == 1,
                  "at most one search results page loads among the guesses (the others share its connection)")
            preloader.dropAll()
        }

        // MARK: Limits

        func rateLimits() async {
            model.newTab(url: nil)
            let saved = preloader.timings
            defer { preloader.timings = saved; preloader.resetSearchLimitForTesting() }
            preloader.resetSearchLimitForTesting()
            preloader.timings.rateLimit = 5
            for index in 1...5 { preload("/rate\(index)"); _ = await until(2) { self.hits("/rate\(index)") == 1 } }
            preload("/rate6")
            await sleep(0.5)
            check(hits("/rate6") == 0, "one limit for every kind: the 6th load in a minute waits (limit 5)")
            let sleeper = model.newTab(url: url("/rate-tab"), select: false)
            preloader.preloadTabs([sleeper], in: model, wakeFirst: true)
            check(!sleeper.isLive, "…a tab wake counts against it too")
            model.close(sleeper)
            preloader.resetSearchLimitForTesting()
            preloader.timings.rateLimit = 100
            preloader.timings.siteLimit = 3
            for index in 1...3 { preload("/site\(index)"); _ = await until(2) { self.hits("/site\(index)") == 1 } }
            preload("/site4")
            await sleep(0.5)
            check(hits("/site4") == 0, "…and at most \(preloader.timings.siteLimit) per site (a site's bot protection)")
            preloader.dropAll()
        }

        // MARK: Links

        func links() async {
            let tab = model.newTab(url: url("/links"))
            guard await loaded(tab, "/links"), let view = tab.webView else { check(false, "links page"); return }
            await sleep(0.3)
            let width = await js(view, "innerWidth") as? Double ?? 0
            func point(_ y: Double) -> NSPoint { AgentInput.windowPoint(view, css: CGPoint(x: 120, y: y), viewportWidth: width) }
            // What WebKit reports for the pointer over a link (TabWebDelegate's mouseDidMoveOverElement):
            // synthetic moves don't reach it in a background window.
            func hover(_ y: Double, _ path: String) async -> Bool {
                AgentInput.move(view, to: point(y))
                let link = url(path)
                tab.hoveredLink = link
                tab.preloadableLink = link
                Preconnect.hover(link, in: view, of: tab)
                return true
            }

            // The same link first warrants only a connection, then a free slot.
            let predicted = url("/l-same")
            preloader.predictedLink(predicted, probability: 0.15, in: view, of: tab)
            check(preloader.pages.isEmpty && hits("/l-same") == 0 && (stats["skip.predicted.connection"] ?? 0) > 0,
                  "weak link prediction warms the connection without a hidden request")
            preloader.predictedLink(predicted, probability: 0.3, in: view, of: tab)
            preloader.predictionEnded(in: view)
            await sleep(0.1)
            check(hits("/l-same") == 0, "a superseded session-storage read cannot revive a prediction")
            preloader.predictedLink(predicted, probability: 0.3, in: view, of: tab)
            check(await hiddenLoaded("/l-same") && preloader.page?.slotKind == .predicted, "a medium link prediction fills a free slot")
            preloader.predictedLink(predicted, probability: 0.7, in: view, of: tab)
            check(preloader.page?.probability == 0.7 && hits("/l-same") == 1, "the same link upgrades without another request")
            // Hover: the predicted page stays available when the pointer enters the link.
            check(await hover(35, "/l-same"), "hover reported")
            check(await hiddenLoaded("/l-same") && preloader.page?.kind == .hover, "hovering a same-site link loads its page hidden")
            let hidden = preloader.page?.host.webView
            check(await until(2) { hidden?.title == "ss:v" }, "…with the page's session storage (same origin) (\(hidden?.title ?? "-"))")
            let request = server.receivedRequests.last { $0.hasPrefix("GET /l-same") }?.lowercased() ?? ""
            check(request.contains("referer: http://127.0.0.1:\(port)/links"), "…and the Referer a click sends")
            // The click takes it over.
            AgentInput.click(view, at: point(35))
            check(await until(2) { tab.webView === hidden } && hits("/l-same") == 1, "clicking it: the tab takes the page over (no second request)")
            check(tab.hasParkedBack && tab.canGoBack, "…the page left is kept for Back")
            let adoptedRecord = tab.record
            let linksHits = hits("/links")
            let backStart = Date()
            tab.goBack()
            check(tab.webView === view && tab.url == url("/links") && hits("/links") == linksHits,
                  "Back: the kept page, no request (\(Int(Date().timeIntervalSince(backStart) * 1000)) ms)")
            check(await until(1) { self.controller.webContainer.pageView === view }, "…on screen")
            let backRecord = tab.record
            check(backRecord.state != nil && backRecord.state != adoptedRecord.state && backRecord.url == url("/links"),
                  "a session saved after Back contains the kept page's history")
            check(tab.canGoForward, "…Forward goes to the page it came back from")
            tab.goForward()
            check(tab.webView === hidden && hits("/l-same") == 1 && tab.url == url("/l-same"), "Forward: that page again, no request")
            tab.goBack()
            check(tab.webView === view, "Back again")
            await sleep(0.2)

            // A link the pointer only crosses loads nothing.
            Preconnect.hover(nil, in: view, of: tab)
            preloader.dropAll()
            let crossed = hits("/l-same")
            Preconnect.hover(url("/l-same"), in: view, of: tab)
            await sleep(0.015)
            Preconnect.hover(nil, in: view, of: tab)
            await sleep(0.2)
            check(hits("/l-same") == crossed && !preloader.pages.contains { $0.kind == .hover },
                  "a link crossed in 15 ms loads nothing (hover delay \(Int(Preconnect.hoverDelay * 1000)) ms; \(hits("/l-same") - crossed) requests, \(preloader.pages.map { $0.kind.rawValue + $0.url.path }))")

            // A link with a query (it could be an action): hover only warms the connection; the press loads it.
            check(await hover(85, "/l-query?id=1"), "hover on a link with a query")
            await sleep(0.4)
            check(hits("/l-query?id=1") == 0, "…loads nothing while hovered")
            AgentInput.click(view, at: point(85))
            check(await until(3) { tab.webView?.url == self.url("/l-query?id=1") && tab.webView?.isLoading == false },
                  "pressing it: the page loads as the button goes down and the click takes it over")
            check(hits("/l-query?id=1") == 1 && tab.webView !== view, "…one request")
            tab.goBack()
            check(tab.webView === view && tab.url == url("/links"), "…Back is instant there too")
            await sleep(0.2)

            // Gone from the screen: dropped at once.
            check(await hover(135, "/l-other"), "hover another link")
            check(await hiddenLoaded("/l-other"), "…it loads")
            _ = await js(view, "window.scrollTo(0, 1200); 0")
            check(await until(2) { !self.preloader.pages.contains { $0.url == self.url("/l-other") } } && preloader.lastDrop == .offScreen,
                  "the link scrolled out of view: its page goes at once (\(preloader.lastDrop?.rawValue ?? "-"))")
            _ = await js(view, "window.scrollTo(0, 0); 0")
            await sleep(0.3)
            check(await hover(35, "/l-same"), "hover again")
            check(await until(3) { self.preloader.pages.contains { $0.url == self.url("/l-same") && $0.host.webView?.isLoading == false } },
                  "…loads")
            let other = model.newTab(url: nil)
            check(await until(2) { !self.preloader.pages.contains { $0.kind.isLink } } && preloader.lastDrop == .offScreen,
                  "another tab selected: the link's page goes at once")
            model.close(other)
            model.select(tab)
            await sleep(0.3)

            // Typed into: nothing of the page loads ahead of time any more.
            preloader.documentEdited(view)
            check(!preloader.hoverLink(url("/l-same"), in: view, of: tab), "a page the user typed into: its links load nothing")
            preloader.resetLinkStateForTesting()

            // The next page, once its link is on screen.
            let paged = model.newTab(url: url("/paged"))
            _ = await loaded(paged, "/paged")
            check(await until(4) { self.preloader.pages.contains { $0.kind == .next && $0.url == self.url("/paged-2") } },
                  "a \"next page\" link on screen: that page loads hidden")
            let nextView = preloader.pages.first { $0.kind == .next }?.host.webView
            paged.load(url("/paged-2"))
            check(paged.webView === nextView && nextView != nil, "…and opening it takes it over")
            check(await until(3) { self.hits("/paged-2") == 1 && paged.webView?.isLoading == false },
                  "…its load, still on its way when taken over, finishes in the tab (one request)")
            model.close(paged)

            // A site that handles its own links (pushState on click): its links stop loading ahead of time.
            let spa = model.newTab(url: url("/spa"))
            guard await loaded(spa, "/spa"), let spaView = spa.webView else { return }
            await sleep(0.3)
            let spaWidth = await js(spaView, "innerWidth") as? Double ?? 0
            let routePoint = AgentInput.windowPoint(spaView, css: CGPoint(x: 120, y: 35), viewportWidth: spaWidth)
            spa.hoveredLink = url("/spa-route")
            spa.preloadableLink = url("/spa-route")
            AgentInput.click(spaView, at: routePoint)
            check(await until(2) { spa.webView?.url == self.url("/spa-route") } && spa.webView === spaView,
                  "a click the page handles itself (pushState): the page stays")
            check(await until(2) { !self.preloader.pages.contains { $0.kind.isLink } },
                  "…what was loaded for the link goes")
            Predict.spaBanForTesting = true
            check(!preloader.hoverLink(url("/spa-after"), in: spaView, of: spa), "…and, with the SPA ban on, that site's links load nothing ahead of time any more")
            check(!preloader.linkPassesGateForTesting(url("/spa-after"), in: spaView, of: spa), "…(the link gate refuses them)")
            Predict.spaBanForTesting = false
            check(preloader.linkPassesGateForTesting(url("/spa-after"), in: spaView, of: spa),
                  "…with the switch off (the default), the link gate lets them through")
            Predict.spaBanForTesting = nil
            preloader.resetLinkStateForTesting()
            model.close(spa)
            // Ephemeral SPA routes (e.g. Instagram /stories/...) are skipped even before pushState.
            check(!preloader.hoverLink(url("/stories/alice"), in: view, of: tab),
                  "ephemeral viewer routes (/stories/...) are never preloaded on hover")
            // A hidden preloaded page that returns HTTP 4xx/5xx is dropped and never adopted.
            preload("/http-500")
            check(await until(3) { self.hits("/http-500") >= 1 && self.preloader.page == nil && self.preloader.lastDrop == .failed },
                  "a hidden preloaded page returning HTTP 500 is dropped instead of adopted")
            model.close(tab)
            preloader.dropAll()
        }

        // MARK: New tab page

        func newTabPage() async {
            let target = url("/ntp-site")
            let now = Date()
            NewTabPredictor.shared.setOpeningsForTesting([(target, now), (target, now.addingTimeInterval(-86_400)),
                                                          (url("/ntp-rare"), now.addingTimeInterval(-6 * 3_600))])
            await sleep(0.3)
            let ntp = model.newTab(url: nil)
            check(await hiddenLoaded("/ntp-site") && preloader.page?.kind == .newTab,
                  "a new tab page: what is usually opened from one at this time loads hidden")
            check(hits("/ntp-rare") == 0, "…not what was opened at another time of day")
            let hidden = preloader.page?.host.webView
            controller.open(target)
            check(ntp.webView === hidden && hits("/ntp-site") == 1, "…and opening it takes it over")
            let other = model.newTab(url: nil)
            check(await until(3) { self.preloader.page?.kind == .newTab }, "another new tab page: loads again")
            model.select(ntp)
            check(await until(2) { !self.preloader.pages.contains { $0.kind == .newTab } }, "…and goes once that page is left")
            model.close(other)
            NewTabPredictor.shared.setOpeningsForTesting([])
        }

        // MARK: Unused preloads go away

        /// Whatever was loaded ahead of time and not used goes away by itself, also when no
        /// caller ever says "typing ended" or "the pointer left": the hidden page is closed,
        /// the woken tab sleeps again (the tab stays in the strip; its page is unloaded).
        func nothingStaysLoaded() async {
            let saved = preloader.timings
            preloader.timings.maxUnused = 1.0
            defer { preloader.timings = saved }
            let front = model.newTab(url: nil)
            let mutedState = NSSelectorFromString("_mediaMutedState")
            func isMuted(_ view: WKWebView?) -> Bool? {
                guard let view, view.responds(to: mutedState) else { return nil }
                return (view.value(forKey: "_mediaMutedState") as? UInt ?? 0) != 0
            }

            preload("/unused-page")
            _ = await hiddenLoaded("/unused-page")
            weak var pageView = preloader.page?.host.webView
            weak var pageHost = preloader.page?.host
            check(pageView != nil, "a hidden page is loaded…")
            await sleep(1.4)
            check(preloader.page == nil && preloader.lastDrop == .unused, "…nobody opens it and \"typing ended\" never comes: closed after the cap (\(preloader.lastDrop?.rawValue ?? "-"))")
            check(await until(3) { pageView == nil && pageHost == nil }, "…its web view and its tab are gone from memory")

            let tab = model.newTab(url: url("/unused-tab"), select: false)
            preloader.preloadTabs([tab], in: model, wakeFirst: true)
            check(await loaded(tab, "/unused-tab"), "a sleeping tab is woken…")
            weak var tabView = tab.webView
            if let muted = isMuted(tab.webView) { check(muted, "…silent while nobody has opened it") }
            await sleep(1.4)
            check(!tab.isLive && preloader.woken == nil, "…the pointer is never reported as gone: asleep again after the cap")
            check(await until(3) { tabView == nil }, "…its web view is gone from memory")
            check(model.allTabs.contains(tab) && tab.url == url("/unused-tab") && tab.interactionState != nil, "…the tab itself stays where it was, with its state")

            preloader.preloadTabs([tab], in: model, wakeFirst: true)
            _ = await loaded(tab, "/unused-tab")
            Preconnect.hoverTab(tab, in: model)
            let hoveredView = tab.webView
            await sleep(preloader.timings.maxUnused + 0.2)
            check(hoveredView != nil && tab.webView === hoveredView && Preloader.isWoken(tab),
                  "a hovered result survives the unused timeout until the pointer leaves")
            Preconnect.hoverTab(nil, in: nil)
            tab.isAudible = true   // as if its page had started to play
            preloader.pointerLeft(in: model)
            await sleep(preloader.timings.tabGrace + 0.3)
            check(!tab.isLive, "a woken tab whose page plays sleeps again all the same")
            tab.isAudible = false

            preloader.preloadTabs([tab], in: model, wakeFirst: true)
            _ = await loaded(tab, "/unused-tab")
            model.select(tab)
            if let muted = isMuted(tab.webView) {
                if Tab.mutesAllPages {
                    check(muted, "the user opens a woken tab: it stays muted in a run that mutes every page (-KiteMuteAll)")
                } else {
                    check(!muted, "the user opens a woken tab: its sound is back")
                }
            }
            await sleep(1.4)
            check(tab.isLive && preloader.woken == nil, "…and it stays loaded: it is in use")
            model.select(front)
            model.close(tab)
            check(preloader.page == nil && preloader.woken == nil, "nothing loaded ahead of time is left")
        }

        // MARK: Rule 7, mode

        func budgetAndMode() async {
            model.newTab(url: nil)
            let sleeper = model.newTab(url: url("/bt"), select: false)
            preload("/b1")
            _ = await hiddenLoaded("/b1")
            preloader.preloadTabs([sleeper], in: model, wakeFirst: true)
            let host = preloader.page?.host
            check(host?.isLive == true && sleeper.isLive, "a hidden page and a woken tab at once")
            preload("/b2")
            check(host?.isLive == false && preloader.page?.url == url("/b2") && sleeper.isLive, "…a new typing guess replaces the old one")
            _ = await hiddenLoaded("/b2")
            let saved = preloader.timings.budget
            preloader.timings.budget = 2
            let second = model.newTab(url: url("/bt2"), select: false)
            await sleep(0.05)
            preloader.preloadTabs([second], in: model, wakeFirst: true, probability: 0.3)
            check(!second.isLive && sleeper.isLive && preloader.pages.count + preloader.wokenAll.count == 2,
                  "the budget full (2 here, \(Preloader.Timings.memoryBudget) on this Mac): a medium confidence wake cannot evict useful work")
            preloader.timings.budget = saved
            preload("/b3")
            _ = await hiddenLoaded("/b3")
            Preferences.shared.performanceMode = .efficiency
            check(preloader.page == nil && !sleeper.isLive && preloader.lastDrop == .mode, "switching to Efficiency drops everything")
            Preferences.shared.performanceMode = .performance
        }

        // MARK: Sites' speculation rules

        /// A site's own `<script type=speculationrules>` (WebKit prefetches, SpeculationRulesPrefetchEnabled)
        /// and Kite's hidden page for the same link: one request for the page, not two (https only:
        /// WebKit never prefetches for http).
        func speculationRules() async {
            guard let identity = SelfTestHTTPServer.selfSignedIdentity() else { check(false, "speculation: a test certificate"); return }
            guard let tls = try? SelfTestHTTPServer(tls: identity, routeWithHeaders: { path, headers in
                var response = SelfTestHTTPServer.Response()
                let name = String(path.split(separator: "?").first ?? "")
                let prefetch = (headers["sec-purpose"] ?? headers["purpose"] ?? "").contains("prefetch")
                if name == "/" {
                    let eagerness = path.contains("e=moderate") ? "moderate" : "conservative"
                    func link(_ id: String, _ href: String, top: Int) -> String {
                        "<a id='\(id)' href='\(href)' style='position:absolute;left:20px;top:\(top)px;width:200px;height:30px;display:block'>\(id)</a>"
                    }
                    response.body = Data(("<!doctype html><title>spec</title><body style='margin:0'>"
                        + "<script type=speculationrules>{\"prefetch\":[{\"source\":\"document\",\"where\":{\"href_matches\":\"/*\"},\"eagerness\":\"\(eagerness)\"}]}</script>"
                        + link("t", "/s-target-\(eagerness)", top: 20)).utf8)
                } else {
                    response.body = Data("<!doctype html><title>\(name)</title><p>\(prefetch ? "prefetched" : "fetched")".utf8)
                }
                return response
            }) else { check(false, "speculation: test server"); return }
            let tlsPort = await tls.start()
            defer { tls.stop() }
            if let certificate = { var c: SecCertificate?; SecIdentityCopyCertificate(identity, &c); return c }() {
                let fingerprint = Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
                CertificateExceptions.allow(host: "localhost", fingerprint: fingerprint, isPrivate: false)
            }
            defer { CertificateExceptions.reset() }
            func page(_ query: String) -> URL { URL(string: "https://localhost:\(tlsPort)/?\(query)")! }
            func requests(_ path: String) -> (prefetch: Int, plain: Int) {
                let lines = tls.receivedRequests.filter { $0.hasPrefix("GET \(path) ") }
                let prefetches = lines.filter { $0.lowercased().contains("prefetch") }.count
                return (prefetches, lines.count - prefetches)
            }
            for eagerness in ["conservative", "moderate"] {
                let tab = model.newTab(url: page("e=\(eagerness)"))
                let path = "/s-target-\(eagerness)"
                guard await until(5, { tab.webView?.url?.path == "/" && tab.webView?.isLoading == false }), let view = tab.webView else {
                    check(false, "speculation (\(eagerness)): page loads"); continue
                }
                check(WebFeatureFlags.isEnabled(WebFeatureFlags.speculation, in: view.configuration.preferences) == false,
                      "Performance mode (\(eagerness)): the page leaves link prefetching to Kite (no speculation-rules prefetch)")
                await sleep(0.3)
                let width = await js(view, "innerWidth") as? Double ?? 0
                let point = AgentInput.windowPoint(view, css: CGPoint(x: 120, y: 35), viewportWidth: width)
                let link = URL(string: "https://localhost:\(tlsPort)\(path)")!
                AgentInput.move(view, to: point)
                tab.hoveredLink = link
                tab.preloadableLink = link
                Preconnect.hover(link, in: view, of: tab)
                await sleep(0.8)   // "moderate": WebKit prefetches after 200 ms on the link
                AgentInput.click(view, at: point)
                _ = await until(3) { tab.webView?.url?.path == path && tab.webView?.isLoading == false }
                await sleep(0.3)
                let seen = requests(path)
                note("speculation \(eagerness): \(seen.plain) page load(s), \(seen.prefetch) WebKit prefetch(es) of the link")
                check(tab.webView?.url?.path == path, "speculation rules (\(eagerness)): the click opens the link")
                check(seen.plain + seen.prefetch == 1, "speculation rules (\(eagerness)) and Kite's hidden page: the link is fetched once, not twice (\(seen.plain) + \(seen.prefetch))")
                model.close(tab)
                preloader.dropAll()
            }
            // Pages made in Efficiency prefetch their speculation rules again; an open one follows a switch
            // to Performance (from its next load). The ad blocker and prefetches: EngineSelfTest.
            let key = WebFeatureFlags.speculation
            Preferences.shared.performanceMode = .efficiency
            let tab = model.newTab(url: page("e=moderate"))
            if await until(5, { tab.webView?.url?.path == "/" && tab.webView?.isLoading == false }), let view = tab.webView {
                check(WebFeatureFlags.isEnabled(key, in: view.configuration.preferences) == true,
                      "Efficiency: pages prefetch their speculation rules (Kite loads no links there)")
                Preferences.shared.performanceMode = .performance
                check(await until(1) { WebFeatureFlags.isEnabled(key, in: view.configuration.preferences) == false },
                      "…switched to Performance: the open page's preferences leave them to Kite (from its next load)")
            } else {
                check(false, "speculation: a page in Efficiency")
            }
            Preferences.shared.performanceMode = .performance
            model.close(tab)
        }

        // MARK: Rule 9 (last: predicting stays off for a minute afterwards)

        func memoryPressure() async {
            model.newTab(url: nil)
            let sleeper = model.newTab(url: url("/mp-tab"), select: false)
            preload("/mp")
            _ = await hiddenLoaded("/mp")
            preloader.preloadTabs([sleeper], in: model, wakeFirst: true)
            check(preloader.page != nil && sleeper.isLive, "a hidden page and a woken tab…")
            TabLifecycle.shared.handleMemoryPressure(critical: false)
            check(preloader.page == nil && !sleeper.isLive && preloader.lastDrop == .memoryPressure, "…memory pressure drops both")
            check(!Predict.allowed, "…and Predict.allowed is false for a while")
            preload("/after-pressure")
            preloader.preloadTabs([sleeper], in: model, wakeFirst: true)
            await sleep(1)
            check(hits("/after-pressure") == 0 && !sleeper.isLive, "Predict.allowed false: no request, no wake")
        }

        /// A metered network (Low Data Mode, a hotspot) appearing while something is loaded ahead of
        /// time: it goes at once. (Low Power Mode and heat take the same path.)
        func meteredNetwork() async {
            model.newTab(url: nil)
            let sleeper = model.newTab(url: url("/net-tab"), select: false)
            preload("/net")
            _ = await hiddenLoaded("/net")
            preloader.preloadTabs([sleeper], in: model, wakeFirst: true)
            check(preloader.page != nil && sleeper.isLive, "a hidden page and a woken tab…")
            Predict.ignoresNetwork = false
            Predict.setNetworkRestrictedForTesting(true)
            check(!Predict.allowed && preloader.page == nil && !sleeper.isLive && preloader.lastDrop == .disallowed,
                  "…the network becomes metered: both go at once (drop \(preloader.lastDrop?.rawValue ?? "-"))")
            preload("/net-after")
            await sleep(0.5)
            check(hits("/net-after") == 0, "…and nothing new loads on it")
            Predict.setNetworkRestrictedForTesting(false)
            Predict.ignoresNetwork = true
        }
    }
}
#endif
