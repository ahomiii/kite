#if DEBUG
import AppKit
import WebKit

extension ChromiumWebView {
    /// Trusted input to an offscreen Chromium renderer, without putting the tab under agent control.
    @discardableResult
    func testPointer(at point: CGPoint, hover: Bool = false, flags: NSEvent.ModifierFlags = [], button: String = "left") async -> Bool {
        for type in hover ? ["mouseMoved"] : ["mousePressed", "mouseReleased"] {
            var args: [String: Any] = ["type": type, "x": point.x, "y": point.y, "modifiers": ChromiumAgent.modifiers(flags)]
            if !hover { args["button"] = button; args["clickCount"] = 1 }
            guard (try? await devTools("Input.dispatchMouseEvent", args, timeout: 2)) != nil else { return false }
        }
        return true
    }
}

extension AgentInput {
    static func testLinkClick(_ view: WKWebView, css: CGPoint, viewportWidth: Double, flags: NSEvent.ModifierFlags) async {
        let point = windowPoint(view, css: css, viewportWidth: viewportWidth)
        guard let chromium = view as? ChromiumWebView else { click(view, at: point, flags: flags); return }
        // DevTools delivers the click to the renderer directly, bypassing the AppKit press monitor.
        if let window = view.window, let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: flags,
             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
             context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
            ChromiumPreload.pressedForTesting(event)
        }
        await chromium.testPointer(at: css, flags: flags)
    }
}

/// Debug-only checks and a small benchmark for preloading and performance on Chromium tabs
/// (docs/chromium-engine.md, "Preloading and performance"):
///
///   scripts/chromium-test.sh -KiteChromiumPreloadSelfTest auto [-KiteChromiumLegacySwitches YES]
///
/// The pages come from scripts/chromium-test-server.py (a.html … f.html link to b.html, c.html and slow/…,
/// heavy.html keeps a renderer busy). Prints "CHROMIUM PRELOAD SELFTEST: n passed, m failed", with `note bench …`
/// lines (launch to first page, preloaded vs cold link click, tab switch, renderer memory and CPU of hidden busy
/// tabs), and quits. `-KiteChromiumLegacySwitches YES` runs with the engine switches from before (the
/// benchmark's "before").
@MainActor
enum ChromiumPreloadSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, let base = LaunchArguments.string("KiteChromiumPreloadSelfTest"),
              let url = URL(string: base) else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(app, base: url)
            await runner.run()
            print("CHROMIUM PRELOAD SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        let base: URL
        var passed = 0, failed = 0
        let legacy = ChromiumBoot.legacySwitches   // only reported: every check runs either way
        init(_ app: AppDelegate, base: URL) { self.app = app; self.base = base }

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

        func url(_ path: String) -> URL { base.appendingPathComponent(path) }

        /// How often the server was asked for `path`.
        func hits(_ path: String) async -> Int {
            var parts = URLComponents(url: url("__hits"), resolvingAgainstBaseURL: false)!
            parts.queryItems = [URLQueryItem(name: "path", value: "/" + path)]
            guard let (data, _) = try? await URLSession.shared.data(from: parts.url!) else { return -1 }
            return Int(String(decoding: data, as: UTF8.self)) ?? -1
        }

        func loaded(_ view: WKWebView?, _ target: URL, _ timeout: Double = 15) async -> Bool {
            await until(timeout) { view?.url == target && view?.isLoading == false }
        }

        /// A tab of `window` showing `target`, selected, loaded.
        func openTab(_ target: URL, in window: BrowserWindowController, select: Bool = true) async -> (Tab, ChromiumWebView)? {
            let tab = window.model.newTab(url: target, select: select)
            if !select { tab.makeWebView(size: NSSize(width: 1000, height: 700)) }
            _ = await until(5) { tab.webView != nil }
            guard let view = tab.webView as? ChromiumWebView, await loaded(view, target) else {
                let view = tab.webView as? ChromiumWebView
                note("openTab \(target.lastPathComponent) failed: view \(view != nil) url \(view?.url?.absoluteString ?? "nil") loading \(view?.isLoading ?? false) page \(view?.page.url ?? "nil") \(view?.page.loading ?? false) progress \(view?.page.progress ?? -1) hits \(await hits(target.lastPathComponent)) entries \(view?.navigationEntries.map(\.url.lastPathComponent) ?? []) frozen views \(ChromiumWebView.all.filter(\.isFrozen).count)/\(ChromiumWebView.all.count) renderers \(rendererCount())")
                return nil
            }
            return (tab, view)
        }

        /// The page runs a script (thawed, its main thread free).
        func answers(_ view: ChromiumWebView) async -> Bool {
            ((try? await view.evaluatePage(expression: "1", awaitPromise: false)) as? NSNumber)?.intValue == 1
        }

        /// The page's first contentful paint, seconds since 1970 (nil: not painted).
        func firstPaint(_ view: ChromiumWebView) async -> TimeInterval? {
            let value = try? await view.evaluatePage(expression: "(() => { const p = performance.getEntriesByName('first-contentful-paint')[0]; return p ? performance.timeOrigin + p.startTime : 0; })()", awaitPromise: false)
            guard let ms = (value as? NSNumber)?.doubleValue, ms > 0 else { return nil }
            return ms / 1000
        }

        /// Real Chromium input works off screen. Exercise the same trusted-event checks as a user's click.
        func pointer(_ id: String, in view: ChromiumWebView, hover: Bool = false) async -> Bool {
            let center = "(() => { const r = document.getElementById('\(id)').getBoundingClientRect(); return [r.x + r.width/2, r.y + r.height/2] })()"
            guard let p = try? await view.evaluatePage(expression: center, awaitPromise: false) as? [NSNumber], p.count == 2 else { return false }
            return await view.testPointer(at: CGPoint(x: p[0].doubleValue, y: p[1].doubleValue), hover: hover)
        }

        /// Sample the actual window, including any cover left by the outgoing page.
        func showsSlowPage(_ window: BrowserWindowController) async -> Bool {
            await until(3) {
                guard !window.webContainer.isCovered, let browser = window.window,
                      let shot = ArcGlassSelfTest.Frame.capture(browser) else { return false }
                return shot[shot.width / 2, shot.height / 2].near(ArcRGB(0.2, 0.4, 0.6), 0.03)
            }
        }

        func rendererCount() -> Int {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/ps")
            process.arguments = ["-axo", "ppid=,command="]
            let pipe = Pipe()
            process.standardOutput = pipe
            try? process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let me = String(getpid())
            return String(decoding: data, as: UTF8.self).split(separator: "\n").filter {
                $0.contains("--type=renderer") && $0.split(separator: " ", omittingEmptySubsequences: true).first.map(String.init) == me
            }.count
        }

        /// CPU time the engine's renderer processes used so far, in seconds.
        func rendererCPUSeconds() -> Double {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/ps")
            process.arguments = ["-axo", "ppid=,time=,command="]
            let pipe = Pipe()
            process.standardOutput = pipe
            try? process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let me = getpid()
            var total = 0.0
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") where line.contains("--type=renderer") {
                let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                guard fields.count >= 2, Int32(fields[0]) == me else { continue }
                // [[hh:]mm:]ss.cc
                total += fields[1].split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
            }
            return total
        }

        /// The resident memory of the engine's renderer processes, in MB.
        func rendererMemory() -> Double {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/ps")
            process.arguments = ["-axo", "ppid=,rss=,command="]
            let pipe = Pipe()
            process.standardOutput = pipe
            try? process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let me = getpid()
            var kilobytes = 0.0
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") where line.contains("--type=renderer") {
                let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                guard fields.count >= 2, Int32(fields[0]) == me, let rss = Double(fields[1]) else { continue }
                kilobytes += rss
            }
            return kilobytes / 1024
        }

        static func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return .nan }
            return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        }

        func ms(_ since: CFTimeInterval) -> Double { (CACurrentMediaTime() - since) * 1000 }

        func run() async {
            check(EngineMode.running == .chromium, "the run is on Chromium", "running: \(EngineMode.running)")
            guard ChromiumRuntime.shared.isStarted, let window = app.windows.first else { check(false, "the engine started and a window"); return }
            note("bench switches: \(legacy ? "before (legacy)" : "after")")
            Predict.ignoresNetwork = true
            Preferences.shared.performanceMode = .performance
            Preloader.shared.resetSearchLimitForTesting()
            await sleep(0.2)

            // Launch to first paint: process start to the first page's first two frames.
            let first = url("a.html")
            let firstOpened = CACurrentMediaTime()
            guard let (tabA, viewA) = await openTab(first, in: window) else { check(false, "a Chromium tab loads"); return }
            check(true, "a Chromium tab loads")
            // First paint only on screen (a window off screen draws nothing: then only the load is measured).
            let painted = await firstPaint(viewA).map { String(format: "%.0f ms", ($0 - ChromiumPreloadSelfTest.processStart) * 1000) } ?? "n/a off screen"
            note(String(format: "bench launch→first page loaded %.0f ms (tab opened→loaded %.0f ms), launch→first paint %@",
                        (Date().timeIntervalSince1970 - ChromiumPreloadSelfTest.processStart) * 1000, ms(firstOpened), painted))

            // Chromium's own preloading follows the mode.
            Predict.ignoresNetwork = false
            Predict.setNetworkRestrictedForTesting(true)
            check(ChromiumRuntime.shared.defaultProfile?.preloadPages == false, "a constrained network pauses Chromium's own preloading")
            Predict.ignoresNetwork = true
            Predict.setNetworkRestrictedForTesting(false)
            check(ChromiumRuntime.shared.defaultProfile?.preloadPages == Predict.allowed, "the profile's preloading follows Kite's",
                  "\(String(describing: ChromiumRuntime.shared.defaultProfile?.preloadPages)) vs \(Predict.allowed)")

            // Which engine: EngineMode.engine(for:) of the target.
            let streaming = URL(string: "https://www.netflix.com/browse")!, plain = URL(string: "https://example.com/")!
            check(ChromiumPreload.engine(for: plain) == .chromium && ChromiumPreload.engine(for: streaming) == .chromium,
                  "Chromium mode: every preload is Chromium")
            let running = EngineMode.running
            EngineMode.running = .automatic
            check(ChromiumPreload.engine(for: streaming) == .webkit && ChromiumPreload.engine(for: plain) == .chromium,
                  "Automatic: streaming sites preload in WebKit")
            EngineMode.running = running

            // Typed address (http on loopback: in history first, as rule 4 asks).
            HistoryStore.shared.recordVisit(url: url("seed.html"), title: "seed")
            await sleep(0.3)
            let model = window.model
            let blank = model.newTab(url: nil, select: true)
            let typed = url("c.html")
            Preloader.shared.preloadPages([typed], in: model, load: [true])
            _ = await until(5) { Preloader.shared.page?.url == typed }
            let hidden = Preloader.shared.page?.host.webView
            check(hidden is ChromiumWebView, "a typed address preloads in a Chromium page", String(describing: hidden.map { type(of: $0) }))
            _ = await loaded(hidden, typed)
            check(hidden?.window == nil, "…hidden (in no window)")
            let typedHits = await hits("c.html")
            let key = PageFullscreen.fKeyDefault, original = UserDefaults.standard.object(forKey: key)
            let changed = !PageFullscreen.shared.shortcutEnabled
            UserDefaults.standard.set(changed, forKey: key)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
            window.open(typed)
            check(blank.webView === hidden && hidden != nil, "…and the new tab takes that very page over")
            check(hidden?.window === window.window, "the typed destination is displayed in the window")
            check(ChromiumPreload.adopted >= 1, "…counted as adopted")
            let current = await untilAsync(2) {
                guard let view = blank.webView as? ChromiumWebView else { return false }
                return (try? await view.callAsync("return window.__kiteVideoFEnabled", arguments: [:], frame: nil,
                                                 world: PageWorld(FeatureWorld.world))) as? Bool == changed
            }
            check(current, "the adopted page uses the F setting changed while it was hidden")
            UserDefaults.standard.set(original, forKey: key)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
            await sleep(0.3)
            let typedHitsAfter = await hits("c.html")
            check(typedHitsAfter == typedHits, "…without loading it again", "\(typedHits) → \(typedHitsAfter)")
            check(!((blank.webView as? ChromiumWebView)?.page.temporary ?? true), "…an ordinary engine tab from then on")

            // Site rule → WebKit: the preload follows it.
            EngineMode.siteRules = ["127.0.0.1": .webkit]
            Preloader.shared.preloadPages([url("d.html")], in: model, load: [true])
            _ = await until(5) { Preloader.shared.page?.url == self.url("d.html") }
            let ruled = Preloader.shared.page?.host.webView
            check(ruled != nil && !(ruled is ChromiumWebView), "a site the user put on WebKit preloads in WebKit")
            Preloader.shared.dropAll()
            EngineMode.siteRules = [:]

            // Typed in a live Chromium tab (case 2): the hidden page starts with the tab's history.
            model.select(tabA)
            _ = await until(2) { viewA.window != nil }
            let next = url("e.html")
            Preloader.shared.preloadPages([next], in: model, load: [true])
            _ = await until(5) { Preloader.shared.page?.url == next }
            let carrying = Preloader.shared.page?.host.webView as? ChromiumWebView
            check(ChromiumPreload.carries(carrying), "a typed address in a live tab carries its history")
            _ = await loaded(carrying, next)
            check(carrying?.navigationEntries.map(\.url) == [first, next], "…the page is the entry after the tab's",
                  String(describing: carrying?.navigationEntries.map(\.url.lastPathComponent)))
            tabA.load(next)
            check(tabA.webView === carrying && carrying != nil, "…the tab takes it over")
            _ = await until(3) { tabA.canGoBack }
            check(tabA.canGoBack, "…and can go back")
            tabA.goBack()
            check(await loaded(tabA.webView, first), "…to its page before", tabA.webView?.url?.absoluteString ?? "nil")

            // Hover, then a real click: the click takes the hovered link's page over.
            guard let view = tabA.webView as? ChromiumWebView else { check(false, "the tab's view"); return }
            let hovered = url("b.html")
            _ = await pointer("b", in: view, hover: true)
            _ = await until(2) { tabA.hoveredLink == hovered }
            check(tabA.hoveredLink == hovered && tabA.preloadableLink == hovered, "a hovered link reaches the tab (status, press)")
            _ = await until(3) { Preloader.shared.page?.url == hovered }
            let hoverPage = Preloader.shared.page
            let hoverView = hoverPage?.host.webView
            if hoverPage == nil { note("skips: \(PreloadMetrics.counts.filter { $0.key.contains("skip") })") }
            check(hoverPage?.kind == .hover && hoverPage?.host.webView is ChromiumWebView, "…its page loads hidden in Chromium",
                  String(describing: hoverPage?.kind))
            _ = await loaded(hoverPage?.host.webView, hovered)
            await sleep(0.4)   // LinkPreload.watch reached the page
            let hoverHits = await hits("b.html")
            let clicksBefore = LinkPreload.shared.clicksTaken
            _ = await pointer("b", in: view)
            _ = await until(3) { LinkPreload.shared.clicksTaken > clicksBefore }
            check(LinkPreload.shared.clicksTaken > clicksBefore, "…the page hands the click to Kite (LinkPreload `open`)")
            check(tabA.webView?.url == hovered, "…and the tab shows the link's page")
            check(hoverView != nil && tabA.webView === hoverView, "…the preloaded page itself")
            await sleep(0.3)
            let hoverHitsAfter = await hits("b.html")
            check(hoverHitsAfter == hoverHits, "…not loaded again", "\(hoverHits) → \(hoverHitsAfter)")
            ChromiumPreload.statusText("", in: view)

            // Press (the event monitor's path) on a hovered link.
            if let shown = tabA.webView as? ChromiumWebView, let window = shown.window {
                let pressed = url("c.html")
                tabA.preloadableLink = pressed
                let point = shown.convert(NSPoint(x: shown.bounds.midX, y: shown.bounds.midY), to: nil)
                // The page it replaced covers it until it is on screen (off screen: `presentationWait`).
                let uncovered = await until(3) {
                    var hit = window.contentView?.hitTest(window.contentView?.superview?.convert(point, from: nil) ?? point)
                    while let view = hit, !(view is ChromiumWebView) { hit = view.superview }
                    return hit === shown
                }
                check(uncovered, "the adopted page is uncovered once on screen")
                if let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                    ChromiumPreload.pressedForTesting(event)
                }
                _ = await until(3) { Preloader.shared.page?.url == pressed }
                if Preloader.shared.page?.url != pressed {
                    note("press: presses \(ChromiumPreload.presses) page \(String(describing: Preloader.shared.page?.url)) drop \(String(describing: Preloader.shared.lastDrop)) skips \(PreloadMetrics.counts.filter { $0.key.contains("press") || $0.key.contains("skip") })")
                }
                check(Preloader.shared.page?.kind == .press, "a press on a link of a Chromium page loads it at once", String(describing: Preloader.shared.page?.kind))
                Preloader.shared.dropAll()
                tabA.preloadableLink = nil
            } else {
                check(false, "the adopted page is on screen")
            }

            // Messages: LinkNet's reply handler and LinkPreload's `edited` reach Kite from a Chromium page.
            if let shown = tabA.webView as? ChromiumWebView {
                let reply = try? await shown.callAsync("return await webkit.messageHandlers.kiteLinkNet.postMessage({ k: 'hello' });",
                                                       arguments: [:], frame: nil, world: PageWorld(FeatureWorld.world))
                check(reply is [String: Any], "LinkNet's handler answers a Chromium page", String(describing: reply))
                _ = try? await shown.callAsync("webkit.messageHandlers.kitePreload.postMessage({ k: 'edited', href: location.href });",
                                               arguments: [:], frame: nil, world: PageWorld(FeatureWorld.world))
                check(await until(3) { Preloader.isEdited(shown) }, "LinkPreload's `edited` marks the Chromium document")
            }

            // Spare tab.
            WebEngine.shared.prepareSpareWebView(for: model)
            check(ChromiumPreload.hasSpare, "a spare Chromium tab is made ahead")
            let taken = ChromiumPreload.sparesTaken
            let spareTarget = url("f.html")
            let afterSpare = model.newTab(url: spareTarget, select: true)
            _ = await until(5) { afterSpare.webView != nil }
            let spareView = afterSpare.webView as? ChromiumWebView
            let spareLoaded = await loaded(spareView, spareTarget)
            if !spareLoaded, let spareView { note("after the spare: \(spareView.url?.absoluteString ?? "nil") loading \(spareView.isLoading) page \(spareView.page.url ?? "nil") \(spareView.page.loading ?? false) progress \(spareView.page.progress ?? -1) hits \(await hits("f.html")) frozen views \(ChromiumWebView.all.filter(\.isFrozen).count)/\(ChromiumWebView.all.count) renderers \(rendererCount())") }
            check(spareLoaded, "a tab after the spare loads")
            let spareTab = afterSpare
            check(ChromiumPreload.sparesTaken == taken + 1 && !ChromiumPreload.hasSpare, "…the next new tab takes it")

            // Preconnect from Kite's bridge page.
            if let probe = LaunchArguments.string("KiteChromiumPreconnectProbe").flatMap(URL.init(string:)) {
                let before = await probeConnections()
                ChromiumPreload.preconnect(probe, isPrivate: false)
                let connected = await untilAsync(5) { await self.probeConnections() > before }
                check(connected, "a preconnect from Kite's bridge page opens a connection", "before \(before)")
                let routed = ChromiumPreload.preconnects
                Preconnect.hint(URL(string: "https://preconnect-\(Int.random(in: 1000...9999)).invalid/")!, webView: spareTab.webView, predictive: false)
                check(ChromiumPreload.preconnects == routed + 1, "Preconnect on a Chromium tab goes to Chromium, not WebKit")
            }

            // Hidden pages: the engine's freezing policy holds them; an agent's call still gets an answer.
            if let (bgTab, bgView) = await openTab(url("heavy.html"), in: window, select: false) {
                check(await answers(bgView), "a hidden page answers a call")
                model.select(bgTab)
                _ = await until(2) { bgView.window != nil }
                let switchStart = CACurrentMediaTime()
                check(await answers(bgView), "…and runs once shown")
                note(String(format: "bench background tab shown→its page answers %.0f ms", ms(switchStart)))
                model.select(spareTab)
            }

            // Sleeping a Chromium tab keeps its page in the engine (discarded in place).
            if let (sleeper, sleeperView) = await openTab(url("a.html"), in: window, select: false) {
                _ = sleeperView.load(URLRequest(url: url("b.html")))
                _ = await loaded(sleeperView, url("b.html"))
                sleeper.discard()
                check(!sleeper.isLive && ChromiumSleep.isSleeping(sleeper), "a sleeping Chromium tab is discarded in place")
                check(sleeperView.page.discarded == true, "…the engine discarded it", String(describing: sleeperView.page.discarded))
                check(sleeper.record.state.flatMap { ChromiumTabState.decode($0.data) }?.entries.count == 2,
                      "…its session record keeps the history")
                sleeper.makeWebView(size: NSSize(width: 1000, height: 700))
                check(sleeper.webView === sleeperView, "waking it takes the same page back")
                check(await loaded(sleeperView, url("b.html")), "…which loads again", sleeperView.url?.absoluteString ?? "nil")
                _ = await until(3) { sleeperView.canGoBack }
                check(sleeperView.canGoBack, "…with its history")
                model.close(sleeper)
            }

            check(Preloader.hoverLoads(url("slow/d.html"), from: SearchEngine.google.searchURL("kite")),
                  "Google search results can preload an external link")
            await backToResults(window, preload: true)
            await backToResults(window, preload: false)
            await sleepBeforeCommit(window)
            await quickClicks(window)
            await sleepDuringAdoption(window)
            await switchMode(window)
            await benchmark(window)

            // Memory pressure: the spare goes, hidden pages freeze now (last: it pauses predicting a minute).
            WebEngine.shared.prepareSpareWebView(for: model)
            TabLifecycle.shared.handleMemoryPressure(critical: false)
            check(!ChromiumPreload.hasSpare, "memory pressure drops the spare tab")
            check(ChromiumRuntime.shared.defaultProfile?.preloadPages == false, "the profile pauses with Kite after memory pressure")
        }

        func backToResults(_ window: BrowserWindowController, preload: Bool) async {
            // Loopback is not a search engine. A same-site result exercises hover
            // adoption. A second host exercises Chromium's ordinary cross-site Back.
            var list = URLComponents(url: url("results.html"), resolvingAgainstBaseURL: false)!
            if !preload { list.host = "localhost" }
            let first = list.url!, destination = url("slow/d.html")
            guard let (tab, source) = await openTab(first, in: window) else { check(false, "results page loads"); return }
            defer { window.model.close(tab) }
            _ = try? await source.evaluatePage(expression: """
                document.getElementById('result').href = \(ChromiumScripts.json(destination.absoluteString));
                history.replaceState({page:7}, ''); scrollTo(0,1425)
                """, awaitPromise: false)
            let before = await hits("slow/d.html")
            _ = await pointer("result", in: source, hover: true)
            var view = source
            if preload {
                _ = await until(3) { Preloader.shared.page?.url == destination }
                guard let hidden = Preloader.shared.page?.host.webView as? ChromiumWebView else { check(false, "result preload"); return }
                view = hidden
                check(await loaded(hidden, destination, 4), "the result finishes loading before the click")
                check(await hits("slow/d.html") == before + 1, "hover sent one request")
            }
            _ = try? await source.evaluatePage(expression: "scrollTo(0,1600)", awaitPromise: false)
            _ = await pointer("result", in: source)
            let opened = await until(4) { tab.webView === view && view.url == destination && !view.isLoading && !window.webContainer.isCovered }
            guard opened else { check(false, "opened the result, preload \(preload)"); return }
            check(await hits("slow/d.html") == before + 1, "opening the result used one request, preload \(preload)")
            tab.goBack()
            check(await loaded(view, first), "Back returns to the results")
            let restored = await untilAsync(2) {
                (try? await view.evaluatePage(expression: "scrollY === 1600 && history.state?.page === 7", awaitPromise: false)) as? Bool == true
            }
            check(restored, "Back restores the scroll at click time and the result page state")
            _ = try? await view.evaluatePage(expression: "scrollTo(0,800)", awaitPromise: false)
            guard let next = tab.historyItems(back: false).first, next.url == destination else {
                check(false, "the Forward menu contains the result"); return
            }
            tab.go(to: next)
            check(await loaded(view, destination), "Forward returns to the selected result")
            guard let previous = tab.historyItems(back: true).first, previous.url == first else {
                check(false, "the Back menu contains the results page"); return
            }
            tab.go(to: previous)
            _ = await loaded(view, first)
            let moved = await untilAsync(2) {
                (try? await view.evaluatePage(expression: "scrollY", awaitPromise: false) as? NSNumber)?.intValue == 800
            }
            check(moved, "a second Back uses the new position")
        }

        func sleepBeforeCommit(_ window: BrowserWindowController) async {
            let target = url("slow/f.html")
            let tab = window.model.newTab(url: target, select: false)
            defer { window.model.close(tab) }
            let first = tab.makeWebView(size: NSSize(width: 1000, height: 700))
            await sleep(0.05)
            check(first.kiteCommittedNothing, "the background tab is still waiting for its first page")
            tab.discard()
            window.model.select(tab)
            let visible = await until(4) { tab.webView?.url == target && !tab.isLoading && !window.webContainer.isCovered }
            let heading = try? await (tab.webView as? ChromiumWebView)?.evaluatePage(expression: "document.querySelector('h1')?.innerText", awaitPromise: false)
            check(visible && heading as? String == "slow f", "selecting a tab slept mid-load shows the requested page")
            check(await showsSlowPage(window), "the woken page is visible in the window")
        }

        func switchMode(_ window: BrowserWindowController) async {
            guard LaunchArguments.string(PerformanceMode.defaultsKey) == nil else { return }
            guard let (tab, view) = await openTab(url("a.html"), in: window) else { check(false, "mode test page loads"); return }
            defer { window.model.close(tab) }
            Preferences.shared.performanceMode = .efficiency
            tab.load(url("c.html"))
            check(await loaded(view, url("c.html")), "the tab navigates while preloading is off")
            check(ChromiumRuntime.shared.defaultProfile?.preloadPages == false, "Efficiency disables Chromium preloading")
            let sleeper = await openTab(url("e.html"), in: window, select: false)?.0
            sleeper?.discard()
            Preferences.shared.performanceMode = .performance
            func hasListeners(_ page: ChromiumWebView) async -> Bool {
                await untilAsync(2) {
                    (try? await page.callAsync("return !!(window.__kitePreload && window.__kiteLinkNet)",
                                              arguments: [:], frame: nil, world: PageWorld(FeatureWorld.world))) as? Bool == true
                }
            }
            check(await hasListeners(view), "switching back to Performance restores both listeners in the current page")
            if let sleeper, ChromiumSleep.isSleeping(sleeper), let woken = sleeper.makeWebView() as? ChromiumWebView {
                _ = await loaded(woken, url("e.html"))
                check(await hasListeners(woken), "a tab asleep during the mode change also gets both listeners")
                window.model.close(sleeper)
            } else {
                check(false, "a tab opened in Efficiency slept during the mode change")
            }
            let target = url("slow/b.html"), before = await hits("slow/b.html")
            _ = await pointer("sb", in: view, hover: true)
            _ = await until(2) { Preloader.shared.page?.url == target }
            guard let hidden = Preloader.shared.page?.host.webView else { check(false, "hover after mode switch preloads"); return }
            _ = await untilAsync(2) { await self.hits("slow/b.html") > before }
            _ = await pointer("sb", in: view)
            let taken = await until(2) { tab.webView === hidden }
            check(taken && hidden.isLoading, "a click during a preload takes the page while it is still loading")
            check(await loaded(tab.webView, target), "the in-flight preload finishes in the tab")
            check(await hits("slow/b.html") == before + 1, "an early click does not restart the request")
        }

        /// Clicks at a person's pace: the button goes down some time after the pointer reached the link and comes up
        /// 80 ms later. The page must know by then that Kite holds the link's page, or it loads the page once more.
        func quickClicks(_ window: BrowserWindowController) async {
            var taken = 0, tries = 0, times: [Double: [Double]] = [:]
            for rest in [0.0, 0.03, 0.08, 0.15, 0.3] {
                for _ in 0..<3 {
                    guard let (tab, view) = await openTab(url("a.html"), in: window) else { check(false, "quick click page loads"); return }
                    Preloader.shared.resetSearchLimitForTesting()   // all on one site: more than its share a minute
                    let target = url("slow/b.html"), before = await hits("slow/b.html"), clicks = LinkPreload.shared.clicksTaken
                    let center = "(() => { const r = document.getElementById('sb').getBoundingClientRect(); return [r.x + r.width/2, r.y + r.height/2] })()"
                    guard let p = try? await view.evaluatePage(expression: center, awaitPromise: false) as? [NSNumber], p.count == 2 else { continue }
                    let point = ["x": p[0].doubleValue, "y": p[1].doubleValue]
                    func mouse(_ type: String) async {
                        var args: [String: Any] = point
                        args["type"] = type
                        if type != "mouseMoved" { args["button"] = "left"; args["clickCount"] = 1 }
                        _ = try? await view.devTools("Input.dispatchMouseEvent", args, timeout: 2)
                    }
                    await mouse("mouseMoved")
                    _ = await until(1) { tab.preloadableLink == target }
                    await sleep(rest)
                    Preloader.shared.pressLink(target, in: view, of: tab)   // the press monitor
                    let down = CACurrentMediaTime()
                    async let pressed: Void = mouse("mousePressed")
                    await sleep(0.08)
                    await pressed
                    await mouse("mouseReleased")
                    tries += 1
                    let shown = await until(3) { tab.webView?.url == target && tab.webView?.isLoading == false }
                    times[rest, default: []].append(ms(down))
                    await sleep(0.1)
                    let loads = await hits("slow/b.html") - before, handed = LinkPreload.shared.clicksTaken > clicks
                    if shown, handed, loads == 1 { taken += 1 }
                    note("bench quick click after \(Int(rest * 1000)) ms on the link: \(handed ? "taken over" : "loaded again"), \(loads) request(s), shown \(Int(ms(down))) ms after the press, dropped \(Preloader.shared.lastDrop.map(\.rawValue) ?? "-")")
                    Preloader.shared.dropAll()
                    window.model.close(tab)
                }
            }
            check(taken == tries, "quick clicks take the page over, loaded once", "\(taken) of \(tries)")
            Preloader.shared.resetSearchLimitForTesting()
            let cold = Self.median(times[0] ?? []), hovered = Self.median(times[0.3] ?? [])
            check(hovered < cold - 100, "…and hovering the same link again in another tab loads it ahead", "\(Int(hovered)) ms, unhovered \(Int(cold)) ms")
        }

        func sleepDuringAdoption(_ window: BrowserWindowController) async {
            let first = url("a.html"), target = url("slow/c.html")
            guard let (tab, source) = await openTab(first, in: window) else { check(false, "source tab loads"); return }
            defer { window.model.close(tab) }
            _ = await pointer("sc", in: source, hover: true)
            _ = await until(2) { Preloader.shared.page?.url == target }
            guard let hidden = Preloader.shared.page?.host.webView else { check(false, "a page is loading ahead"); return }
            _ = await pointer("sc", in: source)
            guard await until(2, { tab.webView === hidden }), hidden.isLoading else { check(false, "an unfinished page was adopted"); return }
            check(tab.record.state.flatMap { ChromiumTabState.currentURL($0.data) } == target, "the session keeps the unfinished destination")
            let other = window.model.newTab(url: nil, select: true)
            defer { window.model.close(other) }
            tab.discard()
            window.model.select(tab)
            let loaded = await loaded(tab.webView, target, 5)
            check(loaded && tab.historyItems(back: true).first?.url == first, "a preload slept before commit wakes at the result with Back intact")
        }

        func probeConnections() async -> Int {
            guard let (data, _) = try? await URLSession.shared.data(from: url("__conns")) else { return -1 }
            return Int(String(decoding: data, as: UTF8.self)) ?? -1
        }

        func untilAsync(_ timeout: Double, _ condition: () async -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if await condition() { return true }; await sleep(0.1) }
            return await condition()
        }

        // MARK: Benchmark

        func benchmark(_ window: BrowserWindowController) async {
            let model = window.model
            // A clean slate: one tab.
            let keep = model.newTab(url: url("a.html"), select: true)
            for tab in model.allTabs where tab !== keep { model.close(tab) }
            Preloader.shared.dropAll()
            await sleep(2)
            note(String(format: "bench renderer memory with one tab: %.0f MB", rendererMemory()))
            Preloader.shared.resetSearchLimitForTesting()
            // A link to a far page (300 ms): clicked cold vs clicked after a hover preload.
            var cold: [Double] = [], warm: [Double] = [], coldVisible: [Double] = [], warmVisible: [Double] = []
            for round in 0..<3 {
                for preloaded in [false, true] {
                    guard let (tab, view) = await openTab(url("a.html"), in: window) else { continue }
                    let path = round % 2 == 0 ? "slow/b.html" : "slow/c.html"
                    let target = url(path), before = await hits(path)
                    var hidden: WKWebView?
                    if preloaded {
                        _ = await pointer(round % 2 == 0 ? "sb" : "sc", in: view, hover: true)
                        _ = await until(3) { Preloader.shared.page?.url == target }
                        hidden = Preloader.shared.page?.host.webView
                        let hiddenLoaded = await loaded(hidden, target)
                        if !hiddenLoaded, let hidden = Preloader.shared.page?.host.webView as? ChromiumWebView {
                            let state = try? await hidden.evaluatePage(expression: "document.readyState", awaitPromise: false, timeout: 2)
                            note("hidden \(target.lastPathComponent) not loaded: \(hidden.url?.absoluteString ?? "nil") \(hidden.isLoading)/\(hidden.page.loading ?? false) \(hidden.page.progress ?? -1) \(String(describing: state))")
                        }
                        await sleep(0.3)
                    }
                    let start = CACurrentMediaTime()
                    _ = await pointer(round % 2 == 0 ? "sb" : "sc", in: view)
                    if await until(10, { tab.webView?.url == target && tab.webView?.isLoading == false }) {
                        let elapsed = ms(start)
                        let visible = await showsSlowPage(window)
                        let shown = ms(start)
                        let requests = await hits(path) - before
                        check(requests == 1 && (!preloaded || tab.webView === hidden), "one request for \(path), preload \(preloaded)", "\(requests)")
                        if preloaded { warm.append(elapsed); if visible { warmVisible.append(shown) } }
                        else { cold.append(elapsed); if visible { coldVisible.append(shown) } }
                    } else {
                        let shown = tab.webView as? ChromiumWebView
                        let state = try? await shown?.evaluatePage(expression: "document.readyState + ' ' + performance.getEntriesByType('resource').map(e => e.name + ':' + Math.round(e.duration)).join(',')", awaitPromise: false, timeout: 2)
                        note("click didn't open \(target.lastPathComponent): \(shown?.url?.absoluteString ?? "nil") loading \(shown?.isLoading ?? false)/\(shown?.page.loading ?? false) progress \(shown?.page.progress ?? -1) adopted \(shown !== view) state \(String(describing: state)) clicks \(LinkPreload.shared.clicksTaken)")
                    }
                    ChromiumPreload.statusText("", in: view)
                    Preloader.shared.dropAll()
                    model.close(tab)
                    await sleep(0.2)
                }
            }
            note(String(format: "bench link click→page loaded (300 ms server): cold %.0f ms, preloaded %.0f ms (n=%d/%d)",
                        Self.median(cold), Self.median(warm), cold.count, warm.count))
            check(coldVisible.count == 3 && warmVisible.count == 3, "all cold and preloaded destinations actually paint")
            note(String(format: "bench click→visible window pixels including capture: cold %.0f ms, preloaded %.0f ms",
                        Self.median(coldVisible), Self.median(warmVisible)))

            // Tab switch: select a loaded background tab, until it painted two frames.
            var switches: [Double] = []
            if let (one, _) = await openTab(url("a.html"), in: window), let (two, _) = await openTab(url("b.html"), in: window) {
                for index in 0..<6 {
                    let target = index % 2 == 0 ? one : two
                    await sleep(1.5)
                    let start = CACurrentMediaTime()
                    model.select(target)
                    guard let view = target.webView as? ChromiumWebView else { continue }
                    _ = await until(2) { view.window != nil }
                    _ = await answers(view)
                    switches.append(ms(start))
                }
                model.close(one)
                model.close(two)
            }
            note(String(format: "bench tab switch→its page answers, median %.0f ms (n=%d)", Self.median(switches), switches.count))

            // Renderer memory per tab: six busy tabs in the background, 8 s after they loaded.
            await sleep(1)
            let before = rendererMemory()
            var tabs: [Tab] = []
            for _ in 0..<6 {
                if let (tab, _) = await openTab(url("heavy.html"), in: window, select: false) { tabs.append(tab) }
            }
            await sleep(8)
            let after = rendererMemory()
            note(String(format: "bench renderer memory: %.0f MB before, %.0f MB with %d busy background tabs (%.0f MB a tab)",
                        before, after, tabs.count, (after - before) / Double(max(1, tabs.count))))
            // Which of them the engine froze (a frozen page doesn't answer within a second), and the CPU the
            // renderers used meanwhile.
            let views = tabs.compactMap { $0.webView as? ChromiumWebView }
            let cpuBefore = rendererCPUSeconds()
            var frozenCount = 0
            for second in stride(from: 10, through: 60, by: 10) {
                await sleep(10)
                frozenCount = 0
                for view in views {
                    let answer = try? await view.evaluatePage(expression: "1", awaitPromise: false, timeout: 1)
                    if answer == nil { frozenCount += 1 }
                }
                note("bench busy background tabs not answering (frozen) after \(second + 8) s hidden: \(frozenCount)/\(views.count)")
                if frozenCount == views.count { break }
            }
            note(String(format: "bench renderer CPU while %d busy tabs were hidden: %.1f s", views.count, rendererCPUSeconds() - cpuBefore))
            for tab in tabs { model.close(tab) }
        }
    }

    /// When this process started (seconds since 1970).
    static let processStart: TimeInterval = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return Date().timeIntervalSince1970 }
        let start = info.kp_proc.p_starttime
        return TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1e6
    }()
}
#endif
