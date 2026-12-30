#if DEBUG
import AppKit
import WebKit

/// Debug-only checks for the WebKit engine settings (docs/performance.md, "WebKit engine
/// settings"): the shared process pool's configuration, adaptive 120 Hz, pages closed
/// explicitly, WebKit's process cache (`-KiteProcessCache YES`) and sites' speculation rules
/// (an A/B within the run, including the prefetched-5xx regression check).
///
/// Run invisibly (debug app bundle, own profile):
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO
///        -KitePasswordStore memory -KiteMuteAll YES -KiteEngineSelfTest YES
///        [-KiteSpeculationSite https://…]   also checks a real site's speculation rules (network)
/// Prints "ENGINE SELFTEST: n passed, m failed" and quits.
@MainActor
enum EngineSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteEngineSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(app)
            await runner.run()
            print("ENGINE SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        var passed = 0, failed = 0
        init(_ app: AppDelegate) { self.app = app }

        func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name) \(detail())") }
            fflush(stdout)
        }

        func note(_ text: String) { print("  note \(text)"); fflush(stdout) }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if condition() { return true }; await sleep(0.02) }
            return condition()
        }

        func js(_ webView: WKWebView?, _ body: String) async -> Any? {
            guard let webView else { return nil }
            return try? await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        }

        func load(_ webView: WKWebView?, _ url: String, _ html: String) async {
            guard let webView else { return }
            webView.loadSimulatedRequest(URLRequest(url: URL(string: url)!), responseHTML: html)
            _ = await until(8) { !webView.isLoading && webView.url?.absoluteString == url }
            await sleep(0.2)
        }

        func waitLoaded(_ webView: WKWebView?, _ timeout: Double = 8) async {
            await sleep(0.15)
            _ = await until(timeout) { webView?.isLoading == false }
        }

        func alive(_ pid: pid_t?) -> Bool { pid.map { kill($0, 0) == 0 } ?? false }

        func run() async {
            AdaptiveFrameRate.forceHighRefreshForTesting = true   // test windows are off-screen (no screen)
            if LaunchArguments.bool("KiteSpeculationOnly") { await speculationRules(); return }
            if LaunchArguments.bool("KiteSpeculationProbe") {
                await speculationProbe()
                if let site = LaunchArguments.string("KiteSpeculationSite"), let url = URL(string: site) { await speculationSite(url) }
                return
            }
            await processPool()
            await adaptiveFrameRate()
            await closedPages()
            await processCache()
            await speculationRules()
            if let site = LaunchArguments.string("KiteSpeculationSite"), let url = URL(string: site) { await speculationSite(url) }
        }

        // MARK: Process pool

        /// One pool, built from Kite's configuration, for every web view the app makes.
        func processPool() async {
            let pool = WebEngine.shared.sharedProcessPool
            let configuration = pool.value(forKey: "_configuration") as? NSObject
            check(configuration?.value(forKey: "suspendsWebProcessesAggressivelyOnMemoryPressure") as? Bool == true,
                  "the shared pool suspends hidden pages after 10 s (not 4 min) under memory pressure")
            check(configuration?.value(forKey: "usesWebProcessCache") as? Bool == WebProcessCache.enabled,
                  "WebKit's process cache is \(WebProcessCache.enabled ? "on" : "off") as launched")
            check(configuration?.value(forKey: "prewarmsProcessesAutomatically") as? Bool == false
                  && configuration?.value(forKey: "processSwapsOnNavigation") as? Bool == false,
                  "…its other settings are WebKit's defaults (prewarming and process swaps decided by WebKit)")
            func uses(_ webView: WKWebView?) -> Bool { webView?.configuration.processPool === pool }
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            let tab = model.newTab(url: URL(string: "kite://about"))
            check(uses(tab.webView), "a tab's web view uses it")
            check(WebEngine.cacheModel == 2, "…with the web-browser cache model", "\(WebEngine.cacheModel.map(String.init) ?? "-")")
            let privateModel = BrowserModel(isPrivate: true)
            let privateController = app.openWindow(model: privateModel)
            let privateTab = privateModel.newTab(url: URL(string: "kite://about"))
            let agentPrivate = WebEngine.shared.makeConfiguration(isPrivate: true, group: .agent)
            check(uses(privateTab.webView) && agentPrivate.processPool === pool, "…a private window's and an agent's private one too")
            WebEngine.shared.prepareSpareWebView(for: model)
            await sleep(0.2)
            check(uses(WebEngine.shared.spareWebViewForHints(isPrivate: false)), "…the spare web view")
            let bare = WKWebViewConfiguration()
            WebEngine.shared.useSharedPool(bare)
            check(bare.processPool === pool, "…onboarding and the localStorage importer (useSharedPool)")
            let preloaded = Tab(openerConfiguration: WebEngine.shared.makeConfiguration(isPrivate: false), isPrivate: false)
            check(uses(preloaded.makeWebView()), "…pages loaded ahead of time (Preloader's configuration)")
            preloaded.close()
            WebEngine.shared.dropSpareWebView()
            privateController.window?.close()
            controller.window?.close()
            await sleep(0.3)
        }

        // MARK: Adaptive 120 Hz

        func rafCount(_ webView: WKWebView?, over seconds: Double, during body: (() async -> Void)? = nil) async -> Double {
            let start = (await js(webView, "return window.__frames") as? NSNumber)?.doubleValue ?? 0
            let t0 = CACurrentMediaTime()
            if let body { await body() } else { await sleep(seconds) }
            let end = (await js(webView, "return window.__frames") as? NSNumber)?.doubleValue ?? 0
            return (end - start) / (CACurrentMediaTime() - t0)
        }

        func adaptiveFrameRate() async {
            check(AdaptiveFrameRate.isAdaptive, "pages adapt their frame rate to input (default)")
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            guard let window = controller.window else { check(false, "adaptive: window"); return }
            let tab = model.newTab(url: nil, select: true)
            _ = tab.makeWebView()
            controller.showSelectedTab()
            let animated = "<title>anim</title><body><div id=b style='width:10px;height:10px;background:red'></div>"
                + "<script>window.__frames = 0; (function f() { window.__frames++; b.style.width = (window.__frames % 300) + 'px'; requestAnimationFrame(f) })()</script>"
            await load(tab.webView, "https://frames.kite-selftest.example/", animated)
            check(tab.webView?.window === window, "adaptive: the page is in its window")
            check(WebFeatureFlags.rendersNear60(tab.webView) == true && !AdaptiveFrameRate.isBoosted(tab.webView),
                  "at rest a page renders near 60 fps (WebKit's and Safari's default)")
            let idleRate = await rafCount(tab.webView, over: 1.5)

            // A real event through the app's queue: the event monitor switches at once.
            let switches0 = AdaptiveFrameRate.switches
            let key = String(UnicodeScalar(NSF19FunctionKey)!)
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, characters: key,
                                            charactersIgnoringModifiers: key, isARepeat: false, keyCode: 80) {
                NSApp.postEvent(event, atStart: false)
            }
            check(await until(0.1) { WebFeatureFlags.rendersNear60(tab.webView) == false },
                  "the first input event in the window switches its page to the display's rate (within 100 ms)")
            check(AdaptiveFrameRate.switches == switches0 + 1, "…with one preference change", "\(AdaptiveFrameRate.switches - switches0)")

            // Continuous input (a scroll with momentum): no further changes, stays up.
            let inputRate = await rafCount(tab.webView, over: 0) {
                for _ in 0..<30 { AdaptiveFrameRate.noteInput(in: window); await self.sleep(0.05) }
            }
            check(AdaptiveFrameRate.switches == switches0 + 1 && WebFeatureFlags.rendersNear60(tab.webView) == false,
                  "…and stays there while input continues, without further preference changes", "\(AdaptiveFrameRate.switches - switches0)")
            await sleep(AdaptiveFrameRate.calmSeconds - 0.6)
            check(WebFeatureFlags.rendersNear60(tab.webView) == false, "…and shortly after the last input (\(AdaptiveFrameRate.calmSeconds) s calm period)")
            check(await until(1.2) { WebFeatureFlags.rendersNear60(tab.webView) == true },
                  "then back to near 60 fps")
            check(AdaptiveFrameRate.switches == switches0 + 2, "one burst of input: two preference changes in all", "\(AdaptiveFrameRate.switches - switches0)")
            let calmRate = await rafCount(tab.webView, over: 1.5)
            note("rendering updates per second: rest \(Int(idleRate)), input \(Int(inputRate)), calm again \(Int(calmRate)) (off-screen windows: the display link may cap both)")
            if inputRate > 90 {
                check(inputRate > idleRate * 1.5 && calmRate < inputRate * 0.75, "the page really renders faster during input")
            }

            // A tab switched to while the window is in use starts at the display's rate.
            let other = model.newTab(url: nil, select: false)
            _ = other.makeWebView()
            await load(other.webView, "https://frames2.kite-selftest.example/", animated)
            AdaptiveFrameRate.noteInput(in: window)
            model.select(other)
            controller.showSelectedTab()
            check(await until(0.2) { WebFeatureFlags.rendersNear60(other.webView) == false },
                  "a tab shown while the window is in use (⌃Tab) starts at the display's rate")
            check(await until(AdaptiveFrameRate.calmSeconds + 1) {
                WebFeatureFlags.rendersNear60(other.webView) == true && WebFeatureFlags.rendersNear60(tab.webView) == true },
                  "…and both go back to 60 when the window calms down")

            // Pages nobody sees ignore input.
            WebFeatureFlags.setOffscreen(true, for: other.webView)
            AdaptiveFrameRate.noteInput(in: window)
            await sleep(0.05)
            check(WebFeatureFlags.rendersNear60(other.webView) == true, "an off-screen (agent's) page stays near 60 fps whatever the input")
            WebFeatureFlags.setOffscreen(false, for: other.webView)
            check(await until(0.2) { WebFeatureFlags.rendersNear60(other.webView) == false },
                  "…and adapts again once it is shown in a window in use")

            // Input in another window leaves this one alone.
            await sleep(AdaptiveFrameRate.calmSeconds + 0.5)
            let model2 = BrowserModel(isPrivate: false)
            let controller2 = app.openWindow(model: model2)
            _ = model2.newTab(url: URL(string: "kite://about"))
            if let window2 = controller2.window { AdaptiveFrameRate.noteInput(in: window2) }
            await sleep(0.05)
            check(WebFeatureFlags.rendersNear60(other.webView) == true, "input in another window doesn't speed up this one")
            controller2.window?.close()

            // What one preference change costs.
            let pid = other.webView.flatMap(TaskManager.webProcessID)
            if let webView = other.webView, let pid {
                await sleep(AdaptiveFrameRate.calmSeconds + 0.3)
                webView.evaluateJavaScript("window.__stop = 1") { _, _ in }
                let ui0 = CACurrentMediaTime()
                let cpu0 = TaskManager.usage(of: pid)?.cpu ?? 0
                for i in 0..<40 {
                    WebFeatureFlags.setRendersNear60(i % 2 == 0 ? false : true, for: webView)
                    await sleep(0.05)
                }
                let flipping = Double((TaskManager.usage(of: pid)?.cpu ?? 0) - cpu0) / 1e6
                let cpu1 = TaskManager.usage(of: pid)?.cpu ?? 0
                await sleep(2.0)
                let still = Double((TaskManager.usage(of: pid)?.cpu ?? 0) - cpu1) / 1e6
                _ = ui0
                note("web content CPU: 40 preference changes in 2 s \(String(format: "%.1f", flipping)) ms, same page untouched 2 s \(String(format: "%.1f", still)) ms (the page animates)")
                var uiCost = 0.0
                for i in 0..<40 {
                    let t = CACurrentMediaTime()
                    WebFeatureFlags.setRendersNear60(i % 2 == 0 ? false : true, for: webView)
                    uiCost += CACurrentMediaTime() - t
                }
                note("UI main thread per preference change: \(String(format: "%.3f", uiCost / 40 * 1000)) ms")
                check(uiCost / 40 < 0.002, "a preference change costs the UI main thread < 2 ms")
                WebFeatureFlags.setRendersNear60(true, for: webView)
            }
            controller.window?.close()
            await sleep(0.3)
        }

        // MARK: Closing pages

        /// Closed and slept tabs, dropped spares: the page closes and its process exits at once,
        /// even while something still holds the web view.
        func closedPages() async {
            check(WebKitPrivate.closesPages, "pages are closed explicitly (default)")
            WebEngine.shared.dropSpareWebView()
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            _ = model.newTab(url: URL(string: "kite://about"))
            let heavy = "<p id=p>page</p><script>window.big = Array.from({length: 200000}, (_, i) => ({ i }))</script>"

            // Closed tab, its web view still referenced elsewhere.
            let closing = model.newTab(url: nil, select: true)
            _ = closing.makeWebView()
            await load(closing.webView, "https://close.kite-selftest.example/", heavy)
            let held = closing.webView
            let pid = held.flatMap(TaskManager.webProcessID)
            model.close(closing)
            check(await until(2) { held.map(WebKitPrivate.isClosed) == true }, "a closed tab's page closes although its web view is still referenced")
            check(await until(3) { !alive(pid) || WebProcessCache.size > 0 },
                  WebProcessCache.enabled ? "…and its web content process exits or goes into the process cache" : "…and its web content process exits within 3 s",
                  "pid \(String(describing: pid)) alive")
            model.reopenClosedTab()
            let reopened = model.selectedTab
            await waitLoaded(reopened?.webView)
            check(reopened !== closing && reopened?.webView !== held && reopened?.url?.host == "close.kite-selftest.example",
                  "⇧⌘T brings it back in a new web view", reopened?.url?.absoluteString ?? "nil")

            // Slept tab.
            let sleeper = model.newTab(url: nil, select: true)
            _ = sleeper.makeWebView()
            await load(sleeper.webView, "https://sleep.kite-selftest.example/", heavy)
            let sleeping = sleeper.webView
            let sleepPID = sleeping.flatMap(TaskManager.webProcessID)
            model.select(model.allTabs.first { $0 !== sleeper }!)   // Vertical puts a new tab first
            sleeper.discard()
            check(await until(2) { sleeping.map(WebKitPrivate.isClosed) == true } && !sleeper.isLive, "a slept tab's page closes")
            check(await until(3) { !alive(sleepPID) }, "…and its process exits")
            model.select(sleeper)
            await waitLoaded(sleeper.webView)
            check(sleeper.webView !== sleeping && sleeper.isLive && WebKitPrivate.isClosed(sleeper.webView!) == false,
                  "…and it wakes in a new web view")

            // The spare.
            WebEngine.shared.prepareSpareWebView(for: model)
            await sleep(0.3)
            let spare = WebEngine.shared.spareWebViewForHints(isPrivate: false)
            _ = await until(2) { spare.flatMap(TaskManager.webProcessID) != nil }
            let sparePID = spare.flatMap(TaskManager.webProcessID)
            WebEngine.shared.dropSpareWebView()
            check(await until(2) { spare.map(WebKitPrivate.isClosed) == true }, "a dropped spare web view's page closes")
            check(await until(3) { !alive(sparePID) }, "…and its process exits")

            // A page in a picture-in-picture or video fullscreen presentation is left to go with its web view.
            check(sleeper.webView.map(WebKitPrivate.allMediaPresentationsClosed) == true, "no media presentation reads as such (SPI present)")
            controller.window?.close()
            await sleep(0.5)
        }

        // MARK: Process cache

        func processCache() async {
            guard WebProcessCache.enabled else {
                let model = BrowserModel(isPrivate: false)
                let controller = app.openWindow(model: model)
                let tab = model.newTab(url: nil, select: true)
                _ = tab.makeWebView()
                await load(tab.webView, "https://nocache.kite-selftest.example/", "<p>x</p>")
                model.close(tab)
                await sleep(1.2)
                check(WebProcessCache.size == 0, "process cache off: a closed tab's process is not kept", "\(WebProcessCache.size)")
                controller.window?.close()
                await sleep(0.3)
                return
            }
            WebProcessCache.clear()
            let model = BrowserModel(isPrivate: false)
            let controller = app.openWindow(model: model)
            _ = model.newTab(url: URL(string: "kite://about"))
            func open(_ host: String) async -> (Tab, pid_t?, Double) {
                let tab = model.newTab(url: nil, select: true)
                _ = tab.makeWebView()
                let t0 = CACurrentMediaTime()
                await load(tab.webView, "https://\(host)/", "<p>\(host)</p><script>window.big = Array.from({length: 100000}, (_, i) => ({ i, s: 'x' + i }))</script>")
                return (tab, tab.webView.flatMap(TaskManager.webProcessID), (CACurrentMediaTime() - t0) * 1000)
            }
            let (a, pidA, _) = await open("a.kite-cache.example")
            let open0 = pidA.flatMap { TaskManager.usage(of: $0)?.footprint } ?? 0
            model.close(a)
            check(await until(2) { WebProcessCache.size == 1 }, "a closed tab's process goes into WebKit's process cache", "\(WebProcessCache.size)")
            let cached1 = pidA.flatMap { TaskManager.usage(of: $0)?.footprint } ?? 0
            await sleep(32)   // WebKit suspends a cached process after 30 s
            let cached32 = pidA.flatMap { TaskManager.usage(of: $0)?.footprint } ?? 0
            note("a closed tab's process while cached: \(open0 >> 20) MB open → \(cached1 >> 20) MB at 1 s → \(cached32 >> 20) MB at 32 s (without the cache: 0, it exits)")
            let (again, pidAgain, msCached) = await open("a.kite-cache.example")
            check(pidAgain != nil && pidAgain == pidA, "a new tab to the same site takes it back", "\(String(describing: pidA)) → \(String(describing: pidAgain))")
            let (fresh, _, msFresh) = await open("b.kite-cache.example")
            note("page load: cached process \(Int(msCached)) ms, new process \(Int(msFresh)) ms")
            for tab in [again, fresh] { model.close(tab) }
            await sleep(1.5)
            var tabs: [Tab] = []
            for i in 0..<(WebProcessCache.maxProcesses + 1) { tabs.append(await open("c\(i).kite-cache.example").0) }
            for tab in tabs { model.close(tab) }
            check(await until(3) { WebProcessCache.size == 0 }, "more than \(WebProcessCache.maxProcesses) cached processes: Kite empties the cache", "\(WebProcessCache.size)")
            let (slept, sleptPID, _) = await open("d.kite-cache.example")
            model.select(model.allTabs.first!)
            slept.discard()
            check(await until(3) { WebProcessCache.size == 0 && !alive(sleptPID) }, "a slept tab's process doesn't stay in the cache")
            controller.window?.close()
            await sleep(0.5)
        }

        // MARK: Speculation rules

        /// Sites' own `<script type=speculationrules>` prefetches, off (WebKit's default in macOS 27.2)
        /// against on, in the same run: does WebKit prefetch, does the click use it, and never
        /// a prefetched 5xx (WebKit bug 312221: a blank page after a prefetched 503).
        func speculationRules() async {
            let key = "SpeculationRulesPrefetchEnabled"
            // WebKit prefetches for https pages only (measured: never for http://127.0.0.1 or localhost).
            guard let identity = SelfTestHTTPServer.selfSignedIdentity() else { check(false, "speculation: a test certificate"); return }
            guard let server = try? SelfTestHTTPServer(tls: identity, routeWithHeaders: { path, headers in
                var response = SelfTestHTTPServer.Response()
                let prefetch = (headers["sec-purpose"] ?? headers["purpose"] ?? "").contains("prefetch")
                let base = path.split(separator: "?").first.map(String.init) ?? path
                switch base {
                case "/":
                    response.body = Data("""
                    <!doctype html><title>home</title>
                    <script type="speculationrules">{"prefetch":[{"source":"document","where":{"href_matches":"/*"},"eagerness":"moderate"}]}</script>
                    <style>a { display: block; width: 300px; height: 80px; margin: 10px }</style>
                    <a id=t href="/target">t</a> <a id=c href="/cacheable">c</a> <a id=b href="/broken">b</a> <a id=x href="/blocked-by-list">x</a>
                    """.utf8)
                case "/target", "/cacheable":
                    response.delay = 0.4
                    if base == "/cacheable" { response.cacheControl = "private, max-age=60" }
                    response.body = Data("<!doctype html><title>\(base)</title><p id=p>\(base) \(prefetch ? "prefetched" : "fetched")</p>".utf8)
                case "/broken":
                    if prefetch {
                        response.status = "503 Service Unavailable"
                        response.body = Data("<!doctype html><title>error</title>PREFETCH-503".utf8)
                    } else {
                        response.body = Data("<!doctype html><title>broken-ok</title><p id=p>REAL PAGE</p>".utf8)
                    }
                default:
                    response.status = "404 Not Found"
                }
                return response
            }) else { check(false, "speculation: test server"); return }
            let port = await server.start()
            defer { server.stop() }
            func url(_ path: String) -> URL { URL(string: "https://localhost:\(port)\(path)")! }
            let trust = TrustLocalhost()
            var since = 0
            func prefetches(_ path: String) -> Int {
                server.receivedRequests.dropFirst(since).filter { $0.hasPrefix("GET \(path) ") && $0.lowercased().contains("prefetch") }.count
            }
            note("WebKit has \(key): \(WebFeatureFlags.isEnabled(key, in: WKPreferences()) != nil), Kite default \(WebFeatureFlags.flags[key].map(String.init) ?? "WebKit's (off)")")
            var results: [Bool: (prefetched: Int, targetMs: Double, cacheableMs: Double, reused: Bool)] = [:]
            for on in [false, true] {
                let configuration = WebEngine.shared.makeConfiguration(isPrivate: false)
                WebFeatureFlags.setForTesting(key, on, in: configuration.preferences)
                let webView = KiteWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
                webView.navigationDelegate = trust
                // In an off-screen window, so the pointer can rest on a link ("moderate": WordPress's rules).
                let window = NSWindow(contentRect: NSRect(origin: AgentHeadless.offscreenOrigin, size: NSSize(width: 800, height: 600)),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = webView
                AgentHeadless.ignoreOcclusion(webView)
                window.orderBack(nil)
                defer { window.close() }
                let label = on ? "on" : "off"
                let before = server.receivedRequests.count
                since = before
                var hoverPrefetches = 0
                func click(_ id: String, expect path: String) async -> Double {
                    webView.load(URLRequest(url: url("/?\(label)")))
                    await waitLoaded(webView)
                    await sleep(0.3)
                    let rect = await js(webView, "const r = document.getElementById('\(id)').getBoundingClientRect(); return [r.x + 20, r.y + 20]") as? [Double] ?? [20, 20]
                    let point = webView.convert(NSPoint(x: rect[0], y: rect[1]), to: nil)
                    func mouse(_ type: NSEvent.EventType) -> NSEvent? {
                        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                    }
                    if let move = mouse(.mouseMoved) { webView.mouseMoved(with: move) }
                    await sleep(0.8)   // the pointer rests on the link: a "moderate" prefetch goes out
                    hoverPrefetches += prefetches(path)
                    let t0 = CACurrentMediaTime()
                    if let down = mouse(.leftMouseDown) { webView.mouseDown(with: down) }
                    if let up = mouse(.leftMouseUp) { webView.mouseUp(with: up) }
                    _ = await until(5) { webView.url?.path == path && !webView.isLoading }
                    return (CACurrentMediaTime() - t0) * 1000
                }
                let targetMs = await click("t", expect: "/target")
                let targetText = await js(webView, "return document.getElementById('p')?.textContent ?? document.body.innerText") as? String ?? ""
                let cacheableMs = await click("c", expect: "/cacheable")
                let cacheableText = await js(webView, "return document.getElementById('p')?.textContent ?? ''") as? String ?? ""
                _ = await click("b", expect: "/broken")
                let brokenText = await js(webView, "return document.body.innerText") as? String ?? ""
                let deliveryType = await js(webView, "return performance.getEntriesByType('navigation')[0]?.deliveryType ?? 'n/a'") as? String ?? "?"
                let prefetched = prefetches("/target") + prefetches("/cacheable") + prefetches("/broken")
                let reused = targetText.contains("prefetched") || cacheableText.contains("prefetched")
                note("speculation rules \(label): \(prefetched) prefetches (\(hoverPrefetches) counted before the click); click → page /target \(Int(targetMs)) ms ('\(targetText)'), /cacheable \(Int(cacheableMs)) ms ('\(cacheableText)'), deliveryType '\(deliveryType)'; \(server.receivedRequests.count - before) requests")
                check(brokenText.contains("REAL PAGE"), "speculation rules \(label): a link whose prefetch got a 503 opens the real page, never the error or a blank page",
                      "'\(brokenText.prefix(80))'")
                if !on { check(prefetched == 0, "speculation rules off: nothing is prefetched", "\(prefetched)") }
                if on {
                    // The ad blocker (content rule lists) applies to WebKit's prefetches as to any load.
                    let rules = #"[{"trigger":{"url-filter":"blocked-by-list"},"action":{"type":"block"}}]"#
                    let list: WKContentRuleList? = await withCheckedContinuation { done in
                        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "kite-selftest-speculation", encodedContentRuleList: rules) { list, _ in
                            done.resume(returning: list)
                        }
                    }
                    if let list {
                        webView.load(URLRequest(url: url("/?blocker")))
                        await waitLoaded(webView)
                        webView.configuration.userContentController.add(list)
                        await sleep(0.3)
                        let blockedBefore = server.receivedRequests.filter { $0.hasPrefix("GET /blocked-by-list") }.count
                        let rect = await js(webView, "const r = document.getElementById('x').getBoundingClientRect(); return [r.x + 20, r.y + 20]") as? [Double] ?? [20, 20]
                        let point = webView.convert(NSPoint(x: rect[0], y: rect[1]), to: nil)
                        func mouse(_ type: NSEvent.EventType, _ at: NSPoint) -> NSEvent? {
                            NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                        }
                        // Pressed (where the links above were prefetched in this harness), released off the link: no navigation.
                        if let move = mouse(.mouseMoved, point) { webView.mouseMoved(with: move) }
                        await sleep(0.5)
                        if let down = mouse(.leftMouseDown, point) { webView.mouseDown(with: down) }
                        await sleep(0.8)
                        if let up = mouse(.leftMouseUp, webView.convert(NSPoint(x: 780, y: 580), to: nil)) { webView.mouseUp(with: up) }
                        let blocked = server.receivedRequests.filter { $0.hasPrefix("GET /blocked-by-list") }.count - blockedBefore
                        check(prefetched > 0 && blocked == 0 && webView.url?.path == "/",
                              "speculation rules on: the ad blocker's rules apply to WebKit's prefetches (a blocked link is never prefetched)",
                              "prefetches of the other links \(prefetched), blocked link requests \(blocked), page \(webView.url?.path ?? "-")")
                        webView.configuration.userContentController.remove(list)
                        WKContentRuleListStore.default().removeContentRuleList(forIdentifier: "kite-selftest-speculation") { _ in }
                    } else {
                        check(false, "speculation rules on: a test content rule list compiles")
                    }
                }
                results[on] = (prefetched, targetMs, cacheableMs, reused)
            }
            if let on = results[true], let off = results[false] {
                note("speculation A/B: prefetches \(off.prefetched) → \(on.prefetched), reused \(on.reused), click → page /target \(Int(off.targetMs)) → \(Int(on.targetMs)) ms, /cacheable \(Int(off.cacheableMs)) → \(Int(on.cacheableMs)) ms (server delay 400 ms)")
                check(on.prefetched > 0, "speculation rules on: WebKit prefetches the hovered links", "\(on.prefetched)")
            }
        }

        /// Accepts the test server's self-signed certificate (localhost only).
        final class TrustLocalhost: NSObject, WKNavigationDelegate {
            func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                         completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
                if challenge.protectionSpace.host == "localhost", let trust = challenge.protectionSpace.serverTrust {
                    completionHandler(.useCredential, URLCredential(trust: trust))
                } else {
                    completionHandler(.performDefaultHandling, nil)
                }
            }
        }

        /// Which speculation rules this WebKit acts on (exploration, `-KiteSpeculationProbe YES`).
        func speculationProbe() async {
            guard let server = try? SelfTestHTTPServer(routeWithHeaders: { path, headers in
                var response = SelfTestHTTPServer.Response()
                response.cacheControl = nil
                let base = path.split(separator: "?").first.map(String.init) ?? path
                if base.hasPrefix("/page") {
                    let rules = String(base.dropFirst(5))
                    let json: String
                    switch rules {
                    case "1": json = #"{"prefetch":[{"source":"list","urls":["/t1"],"eagerness":"immediate"}]}"#
                    case "2": json = #"{"prefetch":[{"source":"list","urls":["/t2"]}]}"#
                    case "3": json = #"{"prefetch":[{"where":{"href_matches":"/t3*"},"eagerness":"eager"}]}"#
                    case "4": json = #"{"prefetch":[{"where":{"href_matches":"/t4*"},"eagerness":"conservative"}]}"#
                    case "5": json = #"{"prefetch":[{"where":{"href_matches":"/t5*"},"eagerness":"moderate"}]}"#
                    default: json = #"{"prefetch":[{"source":"document","where":{"href_matches":"/*"},"eagerness":"immediate"}]}"#
                    }
                    response.body = Data("<!doctype html><title>p</title><script type=speculationrules>\(json)</script><a id=a style='display:block;width:300px;height:100px' href='/t\(rules)'>link</a>".utf8)
                } else {
                    response.body = Data("<!doctype html><title>t</title>\(headers["sec-purpose"] ?? "-")".utf8)
                }
                return response
            }) else { return }
            let port = await server.start()
            defer { server.stop() }
            let configuration = WebEngine.shared.makeConfiguration(isPrivate: false)
            WebFeatureFlags.setForTesting("SpeculationRulesPrefetchEnabled", true, in: configuration.preferences)
            let webView = KiteWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            let window = NSWindow(contentRect: NSRect(origin: AgentHeadless.offscreenOrigin, size: NSSize(width: 800, height: 600)),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = webView
            AgentHeadless.ignoreOcclusion(webView)
            window.orderBack(nil)
            note("enabled in view: \(WebFeatureFlags.isEnabled("SpeculationRulesPrefetchEnabled", in: webView.configuration.preferences).map(String.init) ?? "?")")
            for variant in ["1", "2", "3", "4", "5", "6"] {
                let before = server.receivedRequests.count
                webView.load(URLRequest(url: URL(string: "http://\(LaunchArguments.string("KiteSpeculationHost") ?? "127.0.0.1"):\(port)/page\(variant)")!))
                await waitLoaded(webView)
                let supports = await js(webView, "return HTMLScriptElement.supports ? HTMLScriptElement.supports('speculationrules') : 'n/a'")
                await sleep(1)
                let rect = await js(webView, "const r = a.getBoundingClientRect(); return [r.x + 20, r.y + 20]") as? [Double] ?? [20, 20]
                let point = webView.convert(NSPoint(x: rect[0], y: rect[1]), to: nil)
                func mouse(_ type: NSEvent.EventType) -> NSEvent? {
                    NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                }
                if let move = mouse(.mouseMoved) { webView.mouseMoved(with: move) }
                await sleep(0.5)
                let afterHover = server.receivedRequests.count - before
                if let down = mouse(.leftMouseDown) { webView.mouseDown(with: down) }
                await sleep(0.3)
                let afterDown = server.receivedRequests.count - before
                if let up = mouse(.leftMouseUp) { webView.mouseUp(with: up) }
                await sleep(1)
                let body = await js(webView, "return location.pathname + ' ' + document.body.innerText") as? String ?? "?"
                let requests = server.receivedRequests.dropFirst(before).map { $0.split(separator: "\r\n").filter { $0.hasPrefix("GET") || $0.lowercased().hasPrefix("sec-purpose") || $0.lowercased().hasPrefix("purpose") }.joined(separator: " / ") }
                note("variant \(variant): supports \(supports ?? "nil"); requests after hover \(afterHover), after down \(afterDown); page '\(body)'; \(requests)")
            }
            window.close()
        }

        /// A real site with speculation rules (network): with the rules on, its links still open their pages.
        func speculationSite(_ site: URL) async {
            for on in [false, true] {
                let configuration = WebEngine.shared.makeConfiguration(isPrivate: false)
                WebFeatureFlags.setForTesting("SpeculationRulesPrefetchEnabled", on, in: configuration.preferences)
                let webView = KiteWebView(frame: NSRect(x: 0, y: 0, width: 1200, height: 900), configuration: configuration)
                let window = NSWindow(contentRect: NSRect(origin: AgentHeadless.offscreenOrigin, size: NSSize(width: 1200, height: 900)),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = webView
                AgentHeadless.ignoreOcclusion(webView)
                window.orderBack(nil)
                webView.load(URLRequest(url: site))
                await waitLoaded(webView, 30)
                await sleep(3)
                let rules = await js(webView, "return [...document.querySelectorAll('script[type=speculationrules]')].map(s => s.textContent.replace(/\\s+/g, ' ').slice(0, 160)).join(' | ')") as? String ?? ""
                if on { note("\(site.host ?? "") rules: \(rules.isEmpty ? "none" : rules)") }
                var blank = 0, tried = 0
                for index in 0..<4 {
                    // The index-th visible same-site link, clicked for real (pointer over it, then down/up).
                    let found = await js(webView, """
                      const links = [...document.querySelectorAll('a[href]')].filter(a => a.href.startsWith(location.origin + '/') && !a.href.includes('#')
                        && a.href !== location.href && !a.target).filter(a => { const r = a.getBoundingClientRect(); return r.width > 20 && r.height > 8 });
                      const a = links[\(index * 3)]; if (!a) return null; a.scrollIntoView({block: 'center'});
                      const r = a.getBoundingClientRect(); return [a.href, r.x + Math.min(10, r.width / 2), r.y + r.height / 2]
                      """) as? [Any]
                    guard let found, found.count == 3, let link = found[0] as? String, let x = found[1] as? Double, let y = found[2] as? Double else { break }
                    tried += 1
                    await sleep(0.3)
                    let point = webView.convert(NSPoint(x: x, y: y), to: nil)
                    func mouse(_ type: NSEvent.EventType) -> NSEvent? {
                        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                    }
                    if let move = mouse(.mouseMoved) { webView.mouseMoved(with: move) }
                    await sleep(1.0)
                    if let down = mouse(.leftMouseDown) { webView.mouseDown(with: down) }
                    await sleep(0.15)
                    if let up = mouse(.leftMouseUp) { webView.mouseUp(with: up) }
                    _ = await until(20) { webView.url?.absoluteString != site.absoluteString && !webView.isLoading }
                    await sleep(1)
                    let length = (await js(webView, "return document.body ? document.body.innerText.length : 0") as? NSNumber)?.intValue ?? 0
                    let timing = await js(webView, """
                      const n = performance.getEntriesByType('navigation')[0];
                      return n ? `type ${n.deliveryType || '-'}, request→response ${Math.round(n.responseStart - n.requestStart)} ms, transfer ${n.transferSize}` : 'n/a'
                      """) as? String ?? "?"
                    note("  \(on ? "on " : "off") \(link) → \(webView.url?.absoluteString ?? "-"): \(length) characters, \(timing)")
                    if length < 200 { blank += 1 }
                    webView.load(URLRequest(url: site))
                    await waitLoaded(webView, 30)
                    await sleep(2)
                }
                check(tried > 0 && blank == 0, "\(site.host ?? ""): speculation rules \(on ? "on" : "off"): its links open full pages", "\(blank) of \(tried) blank")
                window.close()
            }
        }
    }
}
#endif
