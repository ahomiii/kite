#if DEBUG
import AppKit
import WebKit

/// Self-test of Net C, the link net (docs/predict-nets/link-net.md). Background only: an
/// off-screen window, pages from a loopback server, every page muted (the run's -KiteMuteAll),
/// own data dir.
///
///   Kite -KiteBackground YES -KiteDataDir <dir> -KiteMuteAll YES -KiteLinkNetSelfTest YES
///
/// A fixture page with ~285 links (nav, sidebars, a grid of article cards with image, title and
/// comment links, a pager, a footer, external links). A driver script (in Kite's world, test
/// mode only) moves a synthetic pointer over it on a virtual clock: minimum-jerk movements at
/// 120 Hz with Fitts-law durations, curved paths, a corrective sub-movement in a third of them,
/// a dwell on the target and a mouse-down; a user who prefers some kinds of links; movements
/// that end without a click (on a link or on blank space). Prints "  ok …" / "  FAIL …",
/// "  time …" measurements and "LINKNET SELFTEST: n passed, m failed".
@MainActor
enum LinkNetSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteLinkNetSelfTest") else { return }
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
            print("LINKNET SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 280) { MainActor.assumeIsolated { finish("timed out") } }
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
        var tab: Tab!
        var webView: WKWebView { tab.webView! }
        var learning: LinkLearning { LinkLearning.shared }
        var predicted: [URL] = []

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name)") }
            fflush(stdout)
        }

        func note(_ text: String) { print("  time \(text)"); fflush(stdout) }
        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        func until(_ timeout: Double, _ condition: () async -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if await condition() { return true }; await sleep(0.03) }
            return await condition()
        }
        func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

        /// Runs `source` in Kite's world of `view` (default: the test tab's page).
        func js(_ source: String, in view: WKWebView? = nil) async -> Any? {
            let target = view ?? webView
            return await withCheckedContinuation { done in
                target.evaluateJavaScript(source, in: nil, in: FeatureWorld.world) { result in
                    done.resume(returning: try? result.get())
                }
            }
        }

        func stats() async -> [String: Any] {
            (await js("JSON.stringify(window.__kiteLinkNet ? window.__kiteLinkNet._stats() : {})") as? String)
                .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
        }

        func number(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? .nan }

        func run() async {
            server = try? SelfTestHTTPServer(route: { Runner.route($0) })
            guard let server else { check(false, "test server"); return }
            port = await server.start()
            defer { server.stop() }
            Predict.start()   // mode changes reach the parts (idempotent; launch starts it later otherwise)
            Preferences.shared.performanceMode = .performance
            guard Predict.allowed else {
                let process = ProcessInfo.processInfo
                check(false, "Predict.allowed in Performance (low power \(process.isLowPowerModeEnabled), thermal \(process.thermalState.rawValue))")
                return
            }
            LinkNet.testing.acceptsSyntheticEvents = true
            learning.autoTrains = false
            NetWriter.interval = 0   // the file is read after each training
            LinkNet.onPredict = { [weak self] url, _, _ in self?.predicted.append(url) }
            defer { LinkNet.onPredict = nil; LinkNet.testing = LinkNet.Testing() }

            await efficiencyInstallsNothing()
            await privateWindowsGetNothing()
            guard await openFixture() else { return }
            await agentTabs()
            await hiddenTabsWait()
            await loadedLate()
            await coldPredictsNothing()
            await hoverWithoutNet()
            await costBench(label: "cold (no net)")
            guard await trainOnSyntheticSessions() else { return }
            await costBench(label: "net live")
            await hoverAsksTheNet()
            await accuracyBench()
            await neverRegress()
            await automaticTraining()
            await privacy()
            await weightsMadeOnce()
            await forgetReachesHiddenAndLoadingPages()
            await forget()
            await efficiencyStopsPages()
        }

        // MARK: Gate

        func efficiencyInstallsNothing() async {
            Preferences.shared.performanceMode = .efficiency
            let controller = WKUserContentController()
            LinkNet.install(on: controller, isPrivate: false)
            check(controller.userScripts.isEmpty && !LinkNet.isInstalled(on: controller), "Efficiency: install adds no script and no handler")
            check(learning.net == nil && !learning.active, "Efficiency: nothing learned is loaded")
            Preferences.shared.performanceMode = .performance
            let privateController = WKUserContentController()
            LinkNet.install(on: privateController, isPrivate: true)
            check(privateController.userScripts.isEmpty && !LinkNet.isInstalled(on: privateController), "private configuration: install adds nothing")
            let normal = WKUserContentController()
            LinkNet.install(on: normal, isPrivate: false)
            check(normal.userScripts.count == 1 && LinkNet.isInstalled(on: normal), "Performance: a normal configuration gets the script")
        }

        func privateWindowsGetNothing() async {
            let privateModel = BrowserModel(isPrivate: true)
            let privateController = app.openWindow(model: privateModel)
            let privateTab = privateModel.newTab(url: url("/links?private"))
            _ = await until(5) { privateTab.webView?.isLoading == false && privateTab.webView?.url != nil }
            LinkNet.installInOpenTabs()
            if let view = privateTab.webView {
                let type = await js("typeof window.__kiteLinkNet", in: view) as? String
                check(type == "undefined" && !LinkNet.isInstalled(on: view.configuration.userContentController),
                      "private window: installInOpenTabs leaves its page without the script (\(type ?? "nil"))")
                check(!LinkNet.mayRun(in: view), "private window: a page may not run it")
            } else {
                check(false, "private window tab has a web view")
            }
            privateController.window?.close()
        }

        func openFixture() async -> Bool {
            model = BrowserModel(isPrivate: false)
            _ = app.openWindow(model: model)
            tab = model.newTab(url: url("/links"))
            guard await until(8, { tab.webView?.isLoading == false && tab.webView?.url?.path == "/links" }) else {
                check(false, "fixture page loads")
                return false
            }
            LinkNet.installInOpenTabs()
            let installed = await until(3) { await js("typeof window.__kiteLinkNet") as? String == "object" }
            check(installed, "installInOpenTabs: the open page gets the script")
            // One character beyond Latin-1 makes WebKit keep the whole script at two bytes a character, here and in every web process.
            let scripts = webView.configuration.userContentController.userScripts.map(\.source) + [LinkNetScript.source, AutofillScript.source(test: false)]
            let wide = scripts.filter { $0.unicodeScalars.contains { $0.value > 0xFF } }
            check(scripts.count > 5 && wide.isEmpty, "every script a tab's pages get is Latin-1 (\(scripts.count) scripts, \(wide.map { String($0.prefix(40)) }))")
            let links = number(await js("document.links.length"))
            check(links >= 250, "fixture has ~300 links (\(Int(links)))")
            // The user script: the next page of the tab has it too.
            tab.load(url("/links?2"))
            _ = await until(8) { tab.webView?.isLoading == false && tab.webView?.url?.query == "2" }
            check(await until(3) { await js("typeof window.__kiteLinkNet") as? String == "object" }, "the user script runs on the tab's next page")
            check(await js("window.__kiteLinkNet._state()") as? NSNumber == 0, "nothing runs before the pointer first moves (state 0)")
            check(await js("window.__kiteLinkNet.loader === true") as? Bool == true, "only the loader is in the page until then")
            _ = await js("window.__kiteLinkNet._hello(); 1")
            guard await until(3, { await js("window.__kiteLinkNet._state()") as? NSNumber == 2 }) else {
                check(false, "hello: the page is let in")
                return false
            }
            check(LinkNet.runningPages.contains(webView), "hello: the page is let in")
            check(await js("window.__kiteLinkNet.loader === undefined") as? Bool == true, "hello: the script itself took the loader's place")
            _ = await until(3) { number((await stats())["visible"]) > 100 }
            let stats = await stats()
            note("fixture: \(Int(number(stats["links"]))) links, \(Int(number(stats["visible"]))) visible (IntersectionObserver)")
            _ = await js(Self.driver)
            return true
        }

        func agentTabs() async {
            check(LinkNet.mayRun(in: webView), "a normal tab's page may run it")
            tab.agentClient = "selftest"
            check(!LinkNet.mayRun(in: webView), "an agent's tab may not run it")
            tab.agentClient = nil
        }

        /// New weights don't wake hidden tabs: their pages get them when they are shown.
        func hiddenTabsWait() async {
            let other = model.newTab(url: url("/links?other"))
            guard await until(8, { other.webView?.isLoading == false && self.webView.window == nil }) else {
                check(false, "another tab is shown")
                return
            }
            LinkNet.testing.theta = 0.77
            LinkNet.pushConfig()
            await sleep(0.2)
            check(abs(number((await stats())["theta"]) - 0.77) > 0.001, "a hidden tab's page is left alone when the net changes")
            model.select(tab)
            check(await until(3) { abs(number((await stats())["theta"]) - 0.77) < 0.001 }, "…and has the new one once it is shown")
            model.close(other)
            LinkNet.testing.theta = nil
            LinkNet.pushConfig()
            check(await until(3) { abs(number((await stats())["theta"]) - 0.77) > 0.001 }, "the page on screen gets a change at once")
        }

        /// A new tab in front whose page has only the loader.
        func loaderTab(_ query: String) async -> Tab? {
            let new = model.newTab(url: url("/links?\(query)"))
            guard await until(8, { new.webView?.isLoading == false && new.webView?.url?.query == query }), let view = new.webView,
                  await until(3, { await js("window.__kiteLinkNet?.loader === true", in: view) as? Bool == true }) else {
                check(false, "a new tab's page has the loader (\(query))")
                return nil
            }
            return new
        }

        func stats(of view: WKWebView) async -> [String: Any] {
            (await js("JSON.stringify(window.__kiteLinkNet?._stats ? window.__kiteLinkNet._stats() : {})", in: view) as? String)
                .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
        }

        /// A changed config doesn't load the script; a page that loads it later starts with the config of that moment.
        func loadedLate() async {
            guard let late = await loaderTab("late"), let view = late.webView else { return }
            defer { model.close(late); LinkNet.testing.theta = nil; LinkNet.pushConfig() }
            let waits = { await self.js("window.__kiteLinkNet.loader === true && window.__kiteLinkNet._state() === 0", in: view) as? Bool == true }
            LinkNet.testing.theta = 0.61
            LinkNet.pushConfig()
            await sleep(0.2)
            check(await waits(), "a changed config doesn't load the script into a page on screen that has only the loader")
            // The same for a web view that Kite knows: it ran the script, then went to another page.
            _ = await js("window.__kiteLinkNet._hello(); 1", in: view)
            check(await until(3) { abs(number((await stats(of: view))["theta"]) - 0.61) < 0.001 }, "a page that loads the script later starts with the current config")
            late.load(url("/links?late2"))
            _ = await until(8) { view.isLoading == false && view.url?.query == "late2" }
            check(await until(3) { await waits() }, "the tab's next page has only the loader again")
            LinkNet.testing.theta = 0.62
            LinkNet.pushConfig()
            model.select(tab)
            _ = await until(3) { view.window == nil }
            LinkNet.testing.theta = 0.63
            LinkNet.pushConfig()
            model.select(late)
            _ = await until(3) { view.window != nil }
            await sleep(0.2)
            check(await waits(), "…and keeps only it through changes, on screen, hidden and shown again")
            _ = await js("window.__kiteLinkNet._hello(); 1", in: view)
            check(await until(3) { abs(number((await stats(of: view))["theta"]) - 0.63) < 0.001 }, "…and then starts with the newest config")
            let given = LinkNet.testing.configsGiven
            model.select(tab)
            _ = await until(3) { view.window == nil }
            model.select(late)
            _ = await until(3) { view.window != nil }
            await sleep(0.1)
            check(LinkNet.testing.configsGiven == given, "pages shown again get the config only when it changed (\(LinkNet.testing.configsGiven - given) sent)")
        }

        /// One text of the weights per net, however many pages and changes.
        func weightsMadeOnce() async {
            guard learning.net != nil else { check(false, "there is a net"); return }
            _ = learning.weightsJSON
            let made = learning.weightsTextsMade
            for theta in [Float(0.5), 0.6, 0.7] { LinkNet.testing.theta = theta; LinkNet.pushConfig() }
            LinkNet.testing.theta = nil
            LinkNet.pushConfig()
            if let late = await loaderTab("once"), let view = late.webView {
                _ = await js("window.__kiteLinkNet._hello(); 1", in: view)
                check(await until(3) { (await stats(of: view))["live"] as? Bool == true }, "a page that loads the script after the training has the net")
                model.close(late)
            }
            check(made > 0 && learning.weightsTextsMade == made, "the weights' text is made once per net (\(learning.weightsTextsMade - made) more)")
        }

        /// `forget` while one page with the net is hidden, one has only the loader and one is being sent the script.
        func forgetReachesHiddenAndLoadingPages() async {
            guard let waiting = await loaderTab("waiting"), let waitingView = waiting.webView,
                  let loading = await loaderTab("loading"), let loadingView = loading.webView else { return }
            defer { model.close(waiting); model.close(loading); model.select(tab) }
            check(webView.window == nil, "the page with the net is hidden")
            check((await stats())["live"] as? Bool == true, "…and has the net")
            var forgot = false
            LinkNet.testing.onLoad = { LinkNet.testing.onLoad = nil; forgot = true; Predict.forget() }
            _ = await js("window.__kiteLinkNet._hello(); 1", in: loadingView)
            check(await until(3) { forgot }, "forget() comes while a page is being sent the script and the net")
            let ended = await until(3) { number((await stats(of: loadingView))["state"]) == 2 }
            let after = await stats(of: loadingView)
            check(ended && after["live"] as? Bool == false && number(after["weights"]) == 0, "…which ends without the net")
            let hidden = await stats()
            check(webView.window == nil && hidden["live"] as? Bool == false && number(hidden["weights"]) == 0, "a hidden page drops it at once, still hidden")
            _ = await js("window.__kiteLinkNet._hello(); 1", in: waitingView)
            let started = await until(3) { number((await stats(of: waitingView))["state"]) == 2 }
            let late = await stats(of: waitingView)
            check(started && late["live"] as? Bool == false && number(late["weights"]) == 0, "a page that loads the script after forget() gets no old net")
        }

        // MARK: Sessions

        struct Batch {
            var sessions = 0, clicks = 0, okClicks = 0, rightBeforeEnter = 0, rightBeforeHover = 0
            var wrongInClicks = 0, wrongInNone = 0, noneSessions = 0, preds = 0, events = 0
            var leads: [Double] = [], misses = 0, hoverWrongInClicks = 0, hoverWrongInNone = 0
            /// Of the hovers: wrong ones the net lets load, and clicked links it lets load.
            var gatedWrong = 0, gatedRight = 0

            mutating func add(_ d: [String: Any]) {
                func i(_ k: String) -> Int { (d[k] as? NSNumber)?.intValue ?? 0 }
                sessions += i("sessions"); clicks += i("clicks"); okClicks += i("okClicks")
                rightBeforeEnter += i("rightBeforeEnter"); rightBeforeHover += i("rightBeforeHover")
                wrongInClicks += i("wrongInClicks"); wrongInNone += i("wrongInNone"); noneSessions += i("noneSessions")
                preds += i("preds"); events += i("events")
                gatedWrong += i("gatedWrong"); gatedRight += i("gatedRight")
                hoverWrongInClicks += i("hoverWrongInClicks"); hoverWrongInNone += i("hoverWrongInNone")
                leads += (d["leads"] as? [NSNumber] ?? []).map(\.doubleValue)
            }

            var medianLead: Double {
                guard !leads.isEmpty else { return .nan }
                let sorted = leads.sorted()
                return sorted[sorted.count / 2]
            }
        }

        /// `count` synthetic sessions from `seed`, in batches of 40.
        func sessions(_ count: Int, seed: Int) async -> Batch {
            var batch = Batch()
            _ = await js("window.__kiteLinkNetTest.seed(\(seed)); 1")
            var left = count
            while left > 0 {
                let n = min(40, left)
                left -= n
                guard let json = await js("JSON.stringify(window.__kiteLinkNetTest.run(\(n)))") as? String,
                      let d = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
                    check(false, "driver batch ran")
                    return batch
                }
                batch.add(d)
            }
            batch.misses = Int(number((await stats())["misses"]))
            return batch
        }

        func coldPredictsNothing() async {
            let before = LinkNet.predictions
            let batch = await sessions(40, seed: 7)
            learning.flush()
            await sleep(0.3)
            learning.flush()
            check(batch.preds == 0 && LinkNet.predictions == before, "before the net has earned it, nothing is predicted (\(batch.preds) in \(batch.sessions) sessions)")
            check(learning.rowsStored > 0, "…but samples are logged (\(learning.rowsStored) rows)")
        }

        func trainOnSyntheticSessions() async -> Bool {
            let start = Date()
            let batch = await sessions(900, seed: 1)
            await sleep(0.5)
            learning.flush()
            let rows = learning.rowsStored
            note("training sessions: \(batch.sessions) (\(batch.clicks) clicks, \(batch.noneSessions) without) in \(String(format: "%.1f", Date().timeIntervalSince(start))) s, \(batch.events) events, \(rows) rows logged; \(batch.misses) pre-click snapshots so far had the clicked link outside the \(LinkNetScript.candidates) candidates (logged as none)")
            let trainStart = Date()
            let verdict: LinkNetModel.Verdict? = await withCheckedContinuation { done in learning.train { done.resume(returning: $0) } }
            guard let verdict else { check(false, "training produced a net"); return false }
            note(String(format: "training (debug build): %.0f ms; clicks %d, holdout %d groups (%d clicks): top-1 net %.1f %%, baseline %.1f %%; Platt a %.2f b %.2f, θ %.2f",
                        Date().timeIntervalSince(trainStart) * 1000, verdict.clicks, verdict.holdoutGroups, verdict.holdoutClicks,
                        verdict.netTop1 * 100, verdict.baselineTop1 * 100, verdict.a, verdict.b, verdict.theta))
            check(verdict.adopted && learning.net != nil, "a trained net is adopted (no net before)")
            check(FileManager.default.fileExists(atPath: learning.netURL.path), "the net is written to links.net")
            check(verdict.netTop1 > verdict.baselineTop1, "holdout top-1: the net beats the baseline")
            check(verdict.takeover, "the net has earned its place (better than the baseline on the holdout)")
            let live = await until(3) { (await stats())["live"] as? Bool == true }
            check(live, "the page gets the weights (live)")
            return verdict.takeover && live
        }

        func costBench(label: String) async {
            guard let json = await js("JSON.stringify(window.__kiteLinkNetTest.bench())") as? String,
                  let d = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
                check(false, "cost bench ran (\(label))")
                return
            }
            let per120 = number(d["per120"]), per60 = number(d["per60"]), refresh = number(d["refresh"]), still = number(d["still"])
            note(String(format: "cost per mousemove, %@: %.1f µs at 120 Hz, %.1f µs at 60 Hz (every event scores when live), %.1f µs when the pointer did not move; rect refresh %.0f µs (≤ 10/s, ≤ 2/s without scrolling); %d visible links",
                        label, per120 * 1000, per60 * 1000, still * 1000, refresh * 1000, Int(number(d["visible"]))))
            note(String(format: "%.1f %% of those moves entered a link; telling Swift costs %.1f µs each time", number(d["entered"]) * 100, number(d["post"]) * 1000))
            let stats = await stats()
            let held = number(stats["rings"]) + number(stats["scratch"]) + number(stats["weights"])
            note(String(format: "page memory held (typed arrays): %.1f KB, plus one small object per visible link (%d)", held / 1024, Int(number(stats["visible"]))))
            check(per60 < 0.3, String(format: "cost per mousemove under 0.3 ms (%@: %.3f ms)", label, per60))
        }

        func accuracyBench() async {
            predicted.removeAll()
            let before = LinkNet.predictions
            let net = await sessions(400, seed: 2)
            let delivered = LinkNet.predictions - before
            report("net", net)
            note(String(format: "the 70 ms hover alone, same sessions: wrong links per click %.2f, per no-click movement %.2f",
                        Double(net.hoverWrongInClicks) / Double(max(1, net.clicks)), Double(net.hoverWrongInNone) / Double(max(1, net.noneSessions))))
            note(String(format: "the net deciding those hovers: wrong links %d → %d, clicked links still loaded by the hover %d of %d",
                        net.hoverWrongInClicks + net.hoverWrongInNone, net.gatedWrong, net.gatedRight, net.okClicks))
            check(net.preds > 0 && delivered > 0 && predicted.allSatisfy({ $0.host == "127.0.0.1" }),
                  "predictions reach onPredict (\(delivered) of \(net.preds) posted, all fixture links)")
            check(net.rightBeforeEnter > 0, "the net predicts some clicks before the pointer enters the link")
            // The same sessions with the geometric baseline deciding (same stability rule).
            LinkNet.testing.baseline = true
            LinkNet.pushConfig()
            _ = await until(2) { true }
            await predictionHoldsOnItsLink()
            let base = await sessions(400, seed: 2)
            report("baseline (nearest along the heading, no θ)", base)
            LinkNet.testing.baseline = false
            // The decision rule: θ and the streak, on the same sessions.
            for (theta, streak) in [(Float?.none, (2, 20)), (nil, (4, 60)), (0.25, (3, 40)), (0.30, (3, 40)), (0.35, (3, 40)), (0.45, (3, 40)), (0.30, (2, 20))] as [(Float?, (Int, Int))] {
                LinkNet.testing.theta = theta
                LinkNet.testing.streak = (streak.0, streak.1)
                LinkNet.pushConfig()
                await sleep(0.1)
                let b = await sessions(400, seed: 2)
                report(String(format: "net, θ %@, %d updates over ≥ %d ms", theta.map { String(format: "%.2f", $0) } ?? "calibrated", streak.0, streak.1), b)
            }
            LinkNet.testing.theta = nil
            LinkNet.testing.streak = nil
            LinkNet.pushConfig()
            await sleep(0.2)
        }

        /// The page loaded for a predicted link must still be there when the pointer arrives (until
        /// Dec 15 reaching the link ended the prediction, and the hover loaded the page again).
        func predictionHoldsOnItsLink() async {
            let script = """
            (() => {
              const L = window.__kiteLinkNet, a = document.querySelector('a[data-k=title]'), r = a.getBoundingClientRect();
              let T = 9e6;
              const move = (x, y) => { T += 10; L._clock(T); document.dispatchEvent(new MouseEvent('mousemove', { clientX: x, clientY: y, bubbles: true }));
                return L._stats().predicted === a.href; };
              const cx = r.left + r.width / 2, cy = r.top + r.height / 2, sy = Math.min(innerHeight - 5, r.bottom + 260);
              let before = false, on = 0, kept = 0;
              for (let i = 0; i <= 26; i++) {
                const y = sy + (cy - sy) * i / 26, hit = move(cx, y);
                if (y > r.bottom) before = hit; else { on++; if (hit) kept++; }
              }
              for (let i = 1; i < 6; i++) { on++; if (move(cx + i, cy)) kept++; }
              for (let i = 1; i < 12; i++) move(cx, cy + (sy - cy) * i / 12);
              const after = L._stats().predicted === a.href;
              for (let i = 0; i <= 26 && L._stats().predicted !== a.href; i++) move(cx, sy + (cy - sy) * i / 26);
              const again = L._stats().predicted === a.href;
              L.loaded(a.href, false);
              L._idle(T + 250);
              L._idle(T + 2000);
              L._idle(T + 4000);
              document.dispatchEvent(new MouseEvent('mouseout', { bubbles: true, relatedTarget: null }));
              return [before, on, kept, after, again, L._stats().predicted === ''].map(Number).join();
            })()
            """
            let key = "feedback.links.loadedListMiss"
            let previous = PreloadMetrics.counts[key, default: 0]
            let r = (await js(script) as? String ?? "").split(separator: ",").compactMap { Int($0) }
            check(await until(2) { PreloadMetrics.counts[key, default: 0] == previous + 1 },
                  "a real load followed by no click sends one negative example")
            guard r.count == 6 else { check(false, "prediction hand-off script ran"); return }
            check(r[0] == 1, "the link ahead is predicted before the pointer reaches it")
            check(r[1] > 5 && r[1] == r[2], "…and stays predicted while the pointer is on it (\(r[2]) of \(r[1]) moves), so the hover and the click find its page")
            check(r[3] == 0, "…and ends once the pointer moves away again")
            check(r[4] == 1 && r[5] == 1, "the pointer leaves the page: the prediction ends")
        }

        func report(_ label: String, _ b: Batch) {
            let clicks = max(1, b.okClicks)
            note(String(format: "%@: %d sessions, %d clicks on preloadable links, %d without a click: right link predicted before the pointer entered it in %.1f %% (%d), before the 70 ms hover in %.1f %%; median lead over the hover %.0f ms; wrong links per click %.2f, per no-click movement %.2f; %d predictions posted",
                        label, b.sessions, b.okClicks, b.noneSessions, Double(b.rightBeforeEnter) * 100 / Double(clicks), b.rightBeforeEnter,
                        Double(b.rightBeforeHover) * 100 / Double(clicks), b.medianLead, Double(b.wrongInClicks) / Double(max(1, b.clicks)),
                        Double(b.wrongInNone) / Double(max(1, b.noneSessions)), b.preds))
        }

        // MARK: Hover

        /// Links of the page's site on another host (so that a warmed connection can be counted), over
        /// the fixture's left part. `inner` lies on `outer`.
        static let hoverLinks = """
        (() => {
          const add = (id, x, y, w, h) => {
            const a = document.createElement('a');
            a.id = id; a.textContent = id; a.href = `http://www.localhost:${location.port}/h/${id}`;
            a.style.cssText = `position:fixed;z-index:9;background:#eee;left:${x}px;top:${y}px;width:${w}px;height:${h}px`;
            document.body.append(a);
          };
          add('high', 150, 60, 160, 30); add('low', 150, 120, 160, 30); add('own', 150, 180, 160, 30);
          add('outer', 150, 240, 160, 60); add('inner', 160, 255, 30, 30);
          let T = 5e6;
          const L = () => window.__kiteLinkNet;
          const move = (x, y) => { T += 10; L()._clock(T); document.dispatchEvent(new MouseEvent('mousemove', { clientX: x, clientY: y, bubbles: true })); };
          let x = 0, y = 0;
          // A straight movement from the right into the link; a new one begins 420 px away.
          window.__approach = (id, far) => {
            const r = document.getElementById(id).getBoundingClientRect(), tx = r.left + r.width / 2, ty = r.top + r.height / 2;
            if (far) { T += 1000; x = tx + 420; y = ty; }
            const x0 = x, y0 = y;
            for (let i = 0; i <= 26; i++) { x = x0 + (tx - x0) * i / 26; y = y0 + (ty - y0) * i / 26; move(x, y); }
            // What the link was last predicted with, if that prediction still stood on arrival.
            const href = document.getElementById(id).href, said = L()._log().filter((p) => p.href === href);
            return said.length && L()._stats().predicted === href ? said[said.length - 1].p : -1;
          };
          return 1;
        })()
        """

        func hoverLink(_ id: String) -> URL { URL(string: "http://www.localhost:\(port)/h/\(id)")! }

        /// A page with `hoverLinks`, in front, its script running and its links seen.
        func hoverTab(_ query: String) async -> Tab? {
            // http pages load hidden only on a host in history, which the first load looks up.
            let seed = URL(string: "http://www.localhost:\(port)/h/seed-\(query)")!
            HistoryStore.shared.recordVisit(url: seed, title: "seed")
            let new = model.newTab(url: URL(string: "http://localhost:\(port)/links?\(query)")!)
            guard await until(8, { new.webView?.isLoading == false && new.webView?.url?.query == query }), let view = new.webView else {
                check(false, "hover page loads (\(query))")
                return nil
            }
            Preloader.shared.preloadPages([seed], in: model, loadFirst: true, isSearch: false)
            guard await until(3, { server.hits(seed.path) == 1 }) else { check(false, "the fixture's second host loads hidden"); return nil }
            Preloader.shared.dropAll()
            _ = await js(Self.hoverLinks, in: view)
            check(LinkNet.hoverOpinion(of: hoverLink("high"), in: view) == .notLive, "only the loader in the page: the net has no say about a hover")
            _ = await js("window.__kiteLinkNet._hello(); 1", in: view)
            _ = await until(3) { number((await stats(of: view))["state"]) == 2 }
            _ = await js("window.__approach('own', true); 1", in: view)
            guard await until(3, { number((await stats(of: view))["visible"]) > 100 }) else { check(false, "hover page's links are seen"); return nil }
            return new
        }

        /// The pointer rests on `id`'s link, as WebKit reports it: did its page load hidden?
        func rest(on id: String, of tab: Tab) async -> Bool {
            guard let view = tab.webView else { return false }
            let before = server.hits("/h/\(id)")
            Preconnect.resetForTesting()
            Preconnect.hover(hoverLink(id), in: view, of: tab)
            let loaded = await until(0.6) { self.server.hits("/h/\(id)") > before }
            Preconnect.hover(nil, in: view, of: tab)
            Preloader.shared.dropAll()
            return loaded
        }

        func skips(_ reason: String) -> Int { PreloadMetrics.counts["skip.hover.\(reason)", default: 0] }

        /// The script runs but the net has not taken over: hover follows its old rule.
        func hoverWithoutNet() async {
            guard let tab = await hoverTab("hover-cold"), let view = tab.webView else { return }
            defer { model.close(tab) }
            _ = await js("window.__approach('high', true)", in: view)
            check(LinkNet.hoverOpinion(of: hoverLink("high"), in: view) == .notLive, "no net yet: it has no say about a hover")
            let before = skips("linkNet") + skips("linkNetUnscored")
            check(await rest(on: "high", of: tab) && skips("linkNet") + skips("linkNetUnscored") == before, "…and the hovered link loads, as before")
        }

        /// Live: the probability a link had just before the pointer reached it decides.
        func hoverAsksTheNet() async {
            guard let tab = await hoverTab("hover-live"), let view = tab.webView else { return }
            defer { LinkNet.testing.plattB = nil; LinkNet.pushConfig(); model.close(tab) }
            func opinion(_ id: String) -> Float? {
                if case .probability(let p) = LinkNet.hoverOpinion(of: hoverLink(id), in: view) { return p }
                return nil
            }
            func approach(_ id: String, far: Bool = true) async {
                _ = await js("window.__approach('\(id)', \(far))", in: view)
                _ = await until(1) { opinion(id) != nil }
            }
            check(await until(3) { (await stats(of: view))["live"] as? Bool == true }, "the hover page has the net")

            // Where the prediction stood until the pointer arrived, the link has that prediction's
            // probability (posted once per 10 % step). Without the image links, which lead to the same pages.
            _ = await js("document.querySelectorAll('a[data-k=img]').forEach((a) => a.remove()); document.querySelectorAll('a[data-k=title]').forEach((a, i) => { a.id = 'title' + i }); 1", in: view)
            var stood = 0, same = 0, last = ""
            for i in 0..<30 {
                let said = Float(number(await js("window.__approach('title\(i)', true)", in: view)))
                guard said >= 0 else { continue }
                stood += 1
                await sleep(0.05)
                guard case .probability(let p) = LinkNet.hoverOpinion(of: URL(string: "http://localhost:\(port)/a/\(i)")!, in: view) else { continue }
                if Int(p * 10) == Int(said * 10) { same += 1 }
                last = String(format: "%.3f, predicted %.3f", p, said)
            }
            check(stood > 0 && same == stood, "a predicted link has the probability it was predicted with when the pointer enters it (\(same) of \(stood); \(last))")

            // A link inside another one: the outer one keeps its own. The pointer came through the
            // outer one, where a held prediction runs no net on the others.
            await approach("outer")
            let outer = opinion("outer")
            await approach("inner", far: false)
            check(outer != nil && opinion("outer") == outer && opinion("inner") != nil,
                  "a link inside a link: both have a probability (\(outer ?? -1), \(opinion("inner") ?? -1))")

            LinkNet.testing.plattB = 20
            LinkNet.pushConfig()
            await approach("high")
            var before = skips("linkNet")
            check((opinion("high") ?? 0) > 0.9, "a likely link (\(opinion("high") ?? -1))")
            check(await rest(on: "high", of: tab) && skips("linkNet") == before, "…loads when the pointer rests on it")

            LinkNet.testing.plattB = -20
            LinkNet.pushConfig()
            await approach("low")
            check((opinion("low") ?? 1) < 0.1, "an unlikely link (\(opinion("low") ?? -1))")
            check(await !rest(on: "low", of: tab), "…doesn't load when the pointer rests on it")
            check(Preconnect.count == 1 && skips("linkNet") == before + 1, "…only its connection is opened, and the skip is counted (\(Preconnect.count), \(skips("linkNet") - before))")

            before = skips("linkNetUnscored")
            check(LinkNet.hoverOpinion(of: hoverLink("own"), in: view) == .unscored, "a link the pointer reached without a score")
            check(await !rest(on: "own", of: tab) && Preconnect.count == 1 && skips("linkNetUnscored") == before + 1, "…gets only its connection too, counted apart")

            // A press asks nobody.
            let pressed = server.hits("/h/low")
            Preloader.shared.pressLink(hoverLink("low"), in: view, of: tab)
            check(await until(2) { self.server.hits("/h/low") == pressed + 1 }, "pressing the unlikely link loads it")
            Preloader.shared.dropAll()

            // Another document: the net has no say until its script runs there.
            tab.load(URL(string: "http://localhost:\(port)/links?hover-next")!)
            _ = await until(8) { view.isLoading == false && view.url?.query == "hover-next" }
            check(LinkNet.hoverOpinion(of: hoverLink("low"), in: view) == .notLive, "the tab's next page: the last page's probabilities are gone")
            _ = await js(Self.hoverLinks, in: view)   // a link that isn't on the page would be dropped as off screen
            check(await rest(on: "own", of: tab), "…and a hover loads by the old rule")
        }

        // MARK: Learning rules

        func neverRegress() async {
            guard let current = learning.net else { check(false, "never regress: a net to keep"); return }
            learning.flush()
            let url = learning.samplesURL
            let kept: Bool = await Task.detached(priority: .utility) {
                let store = SampleStore(url: url, width: LinkNetModel.width, capacity: LinkNetModel.capacity)
                var (rows, values) = store.readAll()
                // Training rows' labels moved to another row of each group (nonsense), the holdout left
                // as it is: the result must not replace the net.
                let samples = Trainer.Samples(values: values, rows: rows, inputWidth: LinkNetModel.inputWidth, targetWidth: LinkNetModel.targetWidth)
                let holdout = Trainer.holdout(of: samples, objective: LinkNetModel.objective)
                for unit in Trainer.units(of: samples, rows: 0..<holdout.lowerBound, objective: LinkNetModel.objective) where unit.count > 1 {
                    var labels = unit.map { values[$0 * LinkNetModel.width + LinkNetModel.inputWidth] }
                    labels = Array(labels.dropFirst()) + [labels[0]]
                    for (row, label) in zip(unit, labels) { values[row * LinkNetModel.width + LinkNetModel.inputWidth] = label }
                }
                rows = samples.rows
                guard let outcome = LinkNetModel.train(values: values, rows: rows, current: current, seed: 99) else { return false }
                return !outcome.verdict.adopted && outcome.net == current
            }.value
            check(kept, "never regress: a net trained on scrambled labels does not replace the current one")
        }

        func automaticTraining() async {
            let trainings = learning.trainings
            learning.autoTrains = true
            learning.debounce = 0.5
            _ = await sessions(30, seed: 3)
            let trained = await until(90) {   // a debug build's training takes 40 s on a busy Mac
                learning.trainings > trainings && !learning.trainingRunning
            }
            check(trained, "≥ 10 new clicks start a training by themselves (\(learning.trainings - trainings) ran)")
            learning.autoTrains = false
            check(await until(3) { (await stats())["live"] as? Bool == true }, "pages keep a live net after it")
        }

        func privacy() async {
            learning.flush()
            var clean = true
            var bytes = 0
            for file in [learning.samplesURL, learning.netURL] {
                guard let data = try? Data(contentsOf: file) else { clean = false; continue }
                bytes += data.count
                for needle in ["127.0.0.1", "http", "links", "Article", "Story", "/a/", "example.org"] where data.range(of: Data(needle.utf8)) != nil {
                    clean = false
                    print("  ..   \(file.lastPathComponent) contains \(needle)")
                }
            }
            check(clean && bytes > 0, "no URL or link text in links.samples / links.net (\(bytes) bytes)")
            let names = (try? FileManager.default.contentsOfDirectory(atPath: Predict.directory.path)) ?? []
            note("files: \(names.filter { $0.hasPrefix("links") }.sorted().joined(separator: ", "))")
        }

        func forget() async {
            Predict.forget()
            let gone = !FileManager.default.fileExists(atPath: learning.samplesURL.path) && !FileManager.default.fileExists(atPath: learning.netURL.path)
            check(gone, "forget(): links.samples and links.net are gone")
            check(learning.net == nil && learning.rowsStored == 0, "forget(): nothing in memory, the ring is empty")
            check(await until(3) { (await stats())["live"] as? Bool == false }, "forget(): the pages drop the net")
            _ = await sessions(10, seed: 5)
            learning.flush()
            check(learning.rowsStored > 0, "logging starts again after forget()")
        }

        func efficiencyStopsPages() async {
            Preferences.shared.performanceMode = .efficiency
            check(await until(3) { await js("window.__kiteLinkNet._state()") as? NSNumber == -1 }, "Efficiency: the running page stops listening")
            check(!learning.active && learning.net == nil, "Efficiency: the net is unloaded")
            check(!LinkNet.mayRun(in: webView), "Efficiency: no page may run it")
            Preferences.shared.performanceMode = .performance
            LinkNet.installInOpenTabs()
            check(await until(3) { await js("window.__kiteLinkNet._state()") as? NSNumber == 0 }, "Performance again: the page waits for the pointer")
        }

        // MARK: Fixture

        nonisolated static func route(_ path: String) -> SelfTestHTTPServer.Response {
            var response = SelfTestHTTPServer.Response()
            let name = String(path.split(separator: "?").first ?? "")
            response.body = Data((name == "/links" ? fixture : "<!doctype html><title>\(name)</title><p>\(name)</p>").utf8)
            return response
        }

        /// ~285 links: nav 10, left 30, 60 cards × (image, title, comments with a query), pager 9,
        /// right 20 + 6 external, footer 30. The first 8 cards are the "top stories".
        nonisolated static let fixture: String = {
            var html = """
            <!doctype html><html><head><meta charset=utf-8><title>links</title><style>
            body{margin:0;font:12px/16px -apple-system,sans-serif}a{color:#14c;text-decoration:none}
            header nav a{display:inline-block;padding:6px 10px}
            .wrap{display:flex}.left{width:130px}.left a{display:block;padding:1px 8px}
            main{flex:1;display:grid;grid-template-columns:repeat(5,1fr);gap:6px;padding:6px}
            .card{height:64px}.card .im{display:block;width:44px;height:30px;background:#ccc;float:left;margin-right:4px}
            .card .t{display:block;font-weight:600}.card .c{font-size:10px;color:#777}
            .pagination{grid-column:1/-1}.pagination a{padding:2px 6px}
            .right{width:150px}.right a{display:block;padding:1px 6px}
            footer a{display:inline-block;padding:2px 6px}
            </style></head><body><header><nav>
            """
            for i in 0..<10 { html += "<a data-k=nav href=\"/s/\(i)\">Section \(i)</a>" }
            html += "</nav></header><div class=wrap><aside class=left>"
            for i in 0..<30 { html += "<a data-k=side href=\"/t/\(i)\">Topic \(i)</a>" }
            html += "</aside><main>"
            for i in 0..<60 {
                let top = i < 8 ? " data-top=1" : ""
                html += "<div class=card><a data-k=img\(top) class=im href=\"/a/\(i)\"><svg width=44 height=30></svg></a>"
                html += "<a data-k=title\(top) class=t href=\"/a/\(i)\">Story \(i) headline</a>"
                html += "<a data-k=comments class=c href=\"/a/\(i)?c=1\">\(i % 40) comments</a></div>"
            }
            html += "<nav class=pagination aria-label=Pagination>"
            for i in 1...8 { html += "<a data-k=page href=\"/p/\(i)\">\(i)</a>" }
            html += "<a data-k=next rel=next href=\"/p/2\">Next</a></nav></main><aside class=right>"
            for i in 0..<20 { html += "<a data-k=aside href=\"/r/\(i)\">Related \(i)</a>" }
            for i in 0..<6 { html += "<a data-k=ext href=\"https://example.org/x/\(i)\">Elsewhere \(i)</a>" }
            html += "</aside></div><footer>"
            for i in 0..<30 { html += "<a data-k=foot href=\"/f/\(i)\">Footer \(i)</a>" }
            html += "</footer></body></html>"
            return html
        }()

        /// The synthetic user, in Kite's world next to the script (test mode only).
        static let driver = #"""
        window.__kiteLinkNetTest = (() => {
          const L = window.__kiteLinkNet;
          let s = 1;
          const rnd = () => { s = (s + 0x6D2B79F5) | 0; let t = Math.imul(s ^ (s >>> 15), 1 | s);
            t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
          const gauss = () => { let u = 0; while (!u) u = rnd(); return Math.sqrt(-2 * Math.log(u)) * Math.cos(2 * Math.PI * rnd()); };
          let T = 10000, x = 300, y = 300, events = 0;
          const prefs = { title: 4, img: 2, next: 3, comments: 0.6, page: 0.5, nav: 0.8, side: 1, aside: 0.6, foot: 0.3, ext: 0.4 };
          let links = null;
          const collect = () => {
            links = [];
            for (const a of document.querySelectorAll('a[data-k]')) {
              const r = a.getBoundingClientRect();
              if (r.width < 1 || r.bottom < 0 || r.top > innerHeight || r.right < 0 || r.left > innerWidth) continue;
              let w = prefs[a.dataset.k] || 0.5;
              if (a.dataset.top) w *= 3;
              links.push({ a, k: a.dataset.k, w, r, ok: a.dataset.k !== 'comments' && a.dataset.k !== 'ext' });
            }
          };
          const pick = (weighted) => {
            let total = 0;
            for (const l of links) total += weighted ? l.w : 1;
            let r = rnd() * total;
            for (const l of links) { r -= weighted ? l.w : 1; if (r <= 0) return l; }
            return links[links.length - 1];
          };
          // The 70 ms hover: the preloadable link under the pointer and since when.
          let under = null, underSince = 0, hoverWrong = 0, target = null, gatedWrong = 0;
          const admitted = (l) => (L._entered.get(l.a.href) ?? 0) >= 0.2;
          const wrongHover = () => { if (under && under !== target && T - underSince >= 70) { hoverWrong++; if (admitted(under)) gatedWrong++; } };
          const hoverCheck = () => {
            let hit = null;
            for (const l of links) if (l.ok && x >= l.r.left && x <= l.r.right && y >= l.r.top && y <= l.r.bottom) { hit = l; break; }
            if (hit === under) return;
            wrongHover();
            under = hit; underSince = T;
          };
          const endHover = () => { wrongHover(); under = null; };
          const emit = (nx, ny) => {
            nx = Math.max(0, Math.min(innerWidth - 1, nx)); ny = Math.max(0, Math.min(innerHeight - 1, ny));
            L._clock(T);
            document.dispatchEvent(new MouseEvent('mousemove', { clientX: nx, clientY: ny, bubbles: true }));
            x = nx; y = ny; events++;
            if (links) hoverCheck();
          };
          const inRect = (r, px, py) => px >= r.left && px <= r.right && py >= r.top && py <= r.bottom;
          // One minimum-jerk stroke to (tx, ty) over `dur` ms with a curved path; calls `each` per sample.
          const stroke = (tx, ty, dur, curve, each) => {
            const x0 = x, y0 = y, dx = tx - x0, dy = ty - y0, len = Math.hypot(dx, dy) || 1;
            const nx = -dy / len, ny = dx / len;
            let t = 0;
            while (t < dur) {
              const step = 8.33 + (rnd() - 0.5);
              t = Math.min(dur, t + step);
              T += step;
              const k = t / dur, s = k * k * k * (10 - 15 * k + 6 * k * k), bend = curve * Math.sin(Math.PI * s);
              emit(x0 + dx * s + nx * bend + gauss() * 0.3, y0 + dy * s + ny * bend + gauss() * 0.3);
              each && each();
            }
          };
          const fitts = (d, w) => (120 + 110 * Math.log2(d / Math.max(8, w) + 1)) * Math.exp(0.15 * gauss());
          // Goes to a point of rectangle r (two strokes in a third of the movements).
          const reach = (r, each) => {
            const tx = r.left + r.width * (0.2 + 0.6 * rnd()), ty = r.top + r.height * (0.3 + 0.4 * rnd());
            const d = Math.hypot(tx - x, ty - y), dur = fitts(d, Math.min(r.width, r.height * 3));
            const curve = 0.08 * d * gauss();
            if (rnd() < 0.35 && d > 120) {
              const f = 0.85 + 0.1 * rnd(), e = 0.03 * d * gauss();
              const len = d || 1, ux = (tx - x) / len, uy = (ty - y) / len;
              stroke(x + (tx - x) * f - uy * e, y + (ty - y) * f + ux * e, dur * 0.75, curve, each);
              T += 40 * rnd();
              stroke(tx, ty, 120 + 100 * rnd(), 0, each);
            } else {
              stroke(tx, ty, dur, curve, each);
            }
          };
          const session = (out) => {
            if (!links) collect();
            out.sessions++;
            L._log();
            L._entered.clear();
            target = null; gatedWrong = 0;
            if (rnd() < 0.7) {
              target = pick(true);
              let enter = -1;
              reach(target.r, () => { if (enter < 0 && inRect(target.r, x, y)) enter = T; });
              if (enter < 0) enter = T;
              const dwell = 60 + 300 * rnd();
              const steps = Math.floor(rnd() * 3);
              for (let i = 0; i < steps; i++) { T += dwell / (steps + 1); emit(x + (rnd() - 0.5) * 2, y + (rnd() - 0.5) * 2); }
              T += dwell / (steps + 1);
              L._clock(T);
              target.a.dispatchEvent(new MouseEvent('mousedown', { clientX: x, clientY: y, bubbles: true, button: 0 }));
              const preds = L._log();
              out.clicks++;
              out.preds += preds.length;
              const wrong = new Set();
              let right = null;
              for (const p of preds) {
                if (p.href === target.a.href) { if (!right) right = p; } else wrong.add(p.href);
              }
              out.wrongInClicks += wrong.size;
              endHover(); out.hoverWrongInClicks += hoverWrong; hoverWrong = 0;
              if (target.ok) {
                out.okClicks++;
                if (admitted(target)) out.gatedRight++;
                if (right && right.t < enter) { out.rightBeforeEnter++; out.leads.push(enter + 70 - right.t); }
                if (right && right.t < enter + 70) out.rightBeforeHover++;
              }
              T += 100;
            } else {
              out.noneSessions++;
              if (rnd() < 0.5) reach(pick(false).r);
              else reach({ left: rnd() * (innerWidth - 40), top: rnd() * (innerHeight - 40), width: 40, height: 40 });
              const preds = L._log();
              out.preds += preds.length;
              out.wrongInNone += new Set(preds.map((p) => p.href)).size;
              T += 1000; endHover(); out.hoverWrongInNone += hoverWrong; hoverWrong = 0; T -= 1000;
            }
            out.gatedWrong += gatedWrong;
            T += 250; L._idle(T);
            T += 1600 + 900 * rnd(); L._idle(T);
          };
          return {
            seed(v) { s = v | 0; x = 300; y = 300; },
            run(n) {
              const out = { sessions: 0, clicks: 0, okClicks: 0, rightBeforeEnter: 0, rightBeforeHover: 0, wrongInClicks: 0,
                            wrongInNone: 0, noneSessions: 0, preds: 0, events: 0, leads: [],
                            hoverWrongInClicks: 0, hoverWrongInNone: 0, gatedWrong: 0, gatedRight: 0 };
              const e0 = events;
              for (let i = 0; i < n; i++) session(out);
              out.events = events - e0;
              return out;
            },
            // Milliseconds per mousemove: the same zig-zag path at 120 and 60 Hz, minus dispatching
            // an event nobody listens to; and the cost when the pointer did not move.
            bench() {
              const N = 3000;
              const pts = [];
              for (let i = 0; i < N; i++) pts.push([100 + (i * 7) % (innerWidth - 200), 80 + ((i * 3) % (innerHeight - 160))]);
              const run = (type, step) => {
                const t0 = performance.now();
                for (let i = 0; i < N; i++) {
                  T += step; L._clock(T);
                  document.dispatchEvent(new MouseEvent(type, { clientX: pts[i][0], clientY: pts[i][1], bubbles: true }));
                }
                return (performance.now() - t0) / N;
              };
              run('mousemove', 8.33);      // warm-up (JIT)
              const empty = run('kite-bench', 8.33);
              const entries = L._entries(), per120 = run('mousemove', 8.33) - empty, entered = (L._entries() - entries) / N;
              const per60 = run('mousemove', 16.7) - empty;
              const t0 = performance.now();
              for (let i = 0; i < N; i++) { T += 8; L._clock(T); document.dispatchEvent(new MouseEvent('mousemove', { clientX: x, clientY: y, bubbles: true })); }
              const still = (performance.now() - t0) / N - empty;
              T += 2000; L._idle(T); T += 2000; L._idle(T); L._log();
              // What one `enter` message costs the page: only a move that enters a link sends it.
              const p0 = performance.now();
              for (let i = 0; i < 500; i++) webkit.messageHandlers.kiteLinkNet.postMessage({ k: 'enter', links: [{ href: 'http://bench.invalid/a/1', p: 0.1234 }] });
              const post = (performance.now() - p0) / 500;
              return { entered, post, per120, per60, still, refresh: L._refreshCost(50), visible: L._stats().visible };
            },
          };
        })();
        1
        """#
    }
}
#endif
