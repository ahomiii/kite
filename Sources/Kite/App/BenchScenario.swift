import AppKit
import WebKit

#if DEBUG || KITE_BENCH
/// In-process benchmark scenarios (`KITE_BENCH=1 KITE_BENCH_SCENARIO=ui|sites`, see
/// Bench.swift and scripts/bench/harness.py). Inert outside bench mode: nothing here
/// runs, and the only hook elsewhere is `navigationEnded`, which returns at once
/// when no scenario waits.
///
/// Compiled into debug builds and bench builds only (`-Xswiftc -DKITE_BENCH`, which
/// scripts/bench/common.sh passes): the app people install doesn't carry ~60 KB of
/// benchmark code. Launch and memory benchmarks (Bench.swift) work in every build.
@MainActor
enum BenchScenario {
    static let name: String? = Bench.enabled ? ProcessInfo.processInfo.environment["KITE_BENCH_SCENARIO"] : nil
    private static var waiters: [ObjectIdentifier: CheckedContinuation<Bool, Never>] = [:]
    private static var dumpedFirstPage = false
    /// The last navigation error a waiter got (bench results).
    private static var lastError: String?
    /// The site (registrable domain) a waiter expects; a late finish of the previous page doesn't count.
    private static var expectedSites: [ObjectIdentifier: String] = [:]

    /// TabWebDelegate: a main-frame navigation finished (or failed for good).
    static func navigationEnded(_ webView: WKWebView, error: Error?) {
        // KITE_BENCH_WATERFALL=1 without a scenario: the first page's timing (launch runs).
        if name == nil, error == nil, Bench.enabled, !dumpedFirstPage,
           ProcessInfo.processInfo.environment["KITE_BENCH_WATERFALL"] == "1" {
            dumpedFirstPage = true
            Task { @MainActor in
                let timing = await navigationTiming(webView)
                result(["metric": "firstPage", "url": webView.url?.absoluteString ?? "", "nav": timing])
            }
        }
        guard !waiters.isEmpty else { return }
        // A navigation replaced by another one (client redirect): the next one ends it.
        let failure = error as NSError?
        // Replaced by another navigation (client redirect), or interrupted (became a download…).
        if let failure, failure.code == NSURLErrorCancelled || (failure.domain == "WebKitErrorDomain" && failure.code == 102) { return }
        let key = ObjectIdentifier(webView)
        let url = (failure?.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? webView.url
        if let expected = expectedSites[key], BlockerBridge.site(for: url?.host ?? "") != expected { return }
        expectedSites[key] = nil
        if let failure { lastError = "\(failure.domain) \(failure.code)" }
        waiters.removeValue(forKey: key)?.resume(returning: failure == nil)
    }

    /// When each web view last reached its first visually non-empty layout (Bench.renderingProgress).
    private static var renderTimes: [ObjectIdentifier: Double] = [:]

    static func didRender(_ webView: WKWebView) {
        guard name != nil else { return }
        renderTimes[ObjectIdentifier(webView)] = now()
    }

    /// Milliseconds from `start` to `webView`'s first visually non-empty layout after it, if any.
    static func renderTime(_ webView: WKWebView?, since start: Double) -> Double? {
        guard let webView, let time = renderTimes[ObjectIdentifier(webView)], time >= start else { return nil }
        return time - start
    }

    static func start(_ app: AppDelegate, _ controller: BrowserWindowController) {
        guard let name else { return }
        Task { @MainActor in
            await WebEngine.shared.blocker.whenReady()
            Bench.mark("blockerReady")
            await sleep(1.5)
            switch name {
            case "ui": await runUI(app, controller)
            case "sites": await runSites(controller)
            case "input": await runInput(controller)
            case "preconnect": await runPreconnect(controller)
            case "loads": await runLoads(controller)
            case "navcost": await BenchNavCost.run(controller)
            case "history": await runHistory(controller)
            case "perceived": await runPerceived(controller)
            case "tabs": await runTabs(controller)
            case "interact": await runInteract(app, controller)
            case "switch": await runSwitch(controller)
            case "hovers": await runHovers(controller)
            case "rank": await runRank(controller)
            case "lifecycle": await BenchLifecycle.run(controller)
            case "growth": await runGrowth(app, controller)
            case "research": await BenchResearch.run(controller)
            default: break
            }
            Bench.mark("scenarioDone")
        }
    }

    // MARK: Scenarios

    /// A long browsing session on the local pages: KITE_BENCH_ROUNDS rounds (default 12) of 24 page
    /// loads each on KITE_BENCH_SITES_COUNT sites (default 60), back/forward, tabs opened and closed,
    /// the command bar, spaces, groups, a second window. Every round leaves the window as it found it
    /// and then records the app process's footprint and live heap: what keeps rising from round to
    /// round is growth. Ends with 20 s of rest.
    private static func runGrowth(_ app: AppDelegate, _ controller: BrowserWindowController) async {
        guard let window = controller.window,
              let page = ProcessInfo.processInfo.environment["KITE_BENCH_PAGE"].flatMap(URLComponents.init(string:)) else { return }
        let environment = ProcessInfo.processInfo.environment
        let rounds = Int(environment["KITE_BENCH_ROUNDS"] ?? "") ?? 12
        let sites = Int(environment["KITE_BENCH_SITES_COUNT"] ?? "") ?? 60
        let model = controller.model
        installResendHook(window)
        guard let tab = model.selectedTab else { return }
        var serial = 0
        func freshURL() -> URL {
            serial += 1
            var components = page
            components.host = "g\(serial % sites).localhost"
            components.path += "-g\(serial)"
            return components.url!
        }
        func record(_ round: Int, _ phase: String) {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            _ = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
            }
            let heap = mstats()
            result(["metric": "growth", "round": round, "phase": phase, "loads": serial, "footprint": Int(info.phys_footprint),
                    "peak": Int(info.ledger_phys_footprint_peak), "heapUsed": heap.bytes_used, "heapBlocks": heap.chunks_used,
                    "heapTotal": heap.bytes_total])
        }
        record(0, "start")
        if model.spaces.count < 2 {
            model.addSpace(name: "Work", icon: "briefcase.fill")
            model.selectSpace(at: 1)
            model.newTab(url: nil)
            model.selectSpace(at: 0)
        }
        for round in 1...rounds {
            model.select(tab)
            for step in 0..<14 {
                if step % 3 == 2, let current = tab.webView { clickNextLink(current); serial += 1 } else { controller.open(freshURL()) }
                _ = await waitLoad(tab.webView, timeout: 5)
                await sleep(0.1)
            }
            for _ in 0..<2 {
                tab.goBack()
                _ = await waitLoad(tab.webView, timeout: 2)
                tab.goForward()
                _ = await waitLoad(tab.webView, timeout: 2)
            }
            // Ten tabs opened in front, looked at again, grouped, closed.
            var opened: [Tab] = []
            for _ in 0..<10 {
                let new = model.newTab(url: freshURL())
                for _ in 0..<50 where new.webView == nil { await sleep(0.01) }
                _ = await waitLoad(new.webView, timeout: 5)
                opened.append(new)
            }
            for other in opened { model.select(other); await sleep(0.05) }
            model.createGroup(with: Array(opened[2...4]), title: "Round", color: .blue)
            model.groupsDidChange()
            await sleep(0.1)
            model.select(tab)
            for other in opened { model.close(other) }
            await sleep(0.2)
            for _ in 0..<6 {
                if let event = menuKey(#selector(BrowserWindowController.openCommandBar(_:)), window) { dispatch(event, in: window) }
                await sleep(0.05)
                for character in "local" { if let event = key(String(character), code: 0, window) { dispatch(event, in: window) }; await sleep(0.02) }
                await sleep(0.1)
                for _ in 0..<2 { if let event = key("\u{1b}", code: 53, window) { dispatch(event, in: window) } }
                await sleep(0.05)
            }
            for _ in 0..<3 {
                model.selectSpace(at: 1)
                await sleep(0.05)
                model.selectSpace(at: 0)
                await sleep(0.05)
            }
            app.newWindow(nil)
            await sleep(0.3)
            app.windows.last.flatMap { $0 === controller ? nil : $0 }?.window?.close()
            window.makeFirstResponder(tab.webView)
            await sleep(1.2)
            record(round, "round")
            // For the driver's own tools (heap, leaks) between rounds.
            if let pause = environment["KITE_BENCH_GROWTH_PAUSE"].flatMap(Double.init) { await sleep(pause) }
        }
        await sleep(20)
        record(rounds, "rest")
        if let pause = environment["KITE_BENCH_GROWTH_PAUSE"].flatMap(Double.init) { await sleep(pause * 3) }
    }

    /// Switching back to background tabs after they sat hidden for
    /// KITE_BENCH_SWITCH_AFTER seconds (default 200: past tab-lifecycle cleanups).
    /// Per tab: the switch on the main thread, the next presentation update of its
    /// web view (the page is on screen again), and two animation frames in the page
    /// (style, layout and paint of the shown page; display awake only).
    private static func runSwitch(_ controller: BrowserWindowController) async {
        let model = controller.model
        let wait = Double(ProcessInfo.processInfo.environment["KITE_BENCH_SWITCH_AFTER"] ?? "") ?? 200
        await sleep(wait)
        let tabs = model.stripTabs
        for tab in tabs.dropFirst() + tabs.prefix(1) {
            await switchBack(to: tab, label: "", controller)
            await sleep(1.5)
        }
    }

    /// Background tabs beyond the `KiteKeepWhole` most recent give memory back, as the lifecycle timer does, but at a set
    /// moment: the marks tell the harness when to sample. Then back to every tab, least recent first.
    private static func runRank(_ controller: BrowserWindowController) async {
        await sleep(Double(ProcessInfo.processInfo.environment["KITE_BENCH_SWITCH_AFTER"] ?? "") ?? 40)
        // Tabs opened together have no order of use: show each once, so there is one.
        let tabs = controller.model.stripTabs
        for tab in tabs { controller.model.select(tab); await sleep(1) }
        Bench.mark("rankBefore")
        await sleep(4)
        if let keep = TabLifecycle.keptWhole { TabLifecycle.shared.releaseHiddenTabMemory(hiddenFor: 0, keeping: keep) }
        Bench.mark("rankReleased")
        await sleep(24)
        Bench.mark("rankAfter")
        await sleep(4)
        for tab in tabs.dropLast() {
            let released = tab.memoryReleased
            await switchBack(to: tab, label: released ? "released" : "whole", controller)
            await sleep(1)
        }
    }

    /// Selects `tab` and times it (`switchBack` result).
    static func switchBack(to tab: Tab, label: String, _ controller: BrowserWindowController) async {
        let start = now()
        let switchMs = await measure(controller.window) { controller.model.select(tab) }
        guard let webView = tab.webView else { return }
        let presented: Double? = await withCheckedContinuation { continuation in
            var done = false
            let once: @MainActor (Double?) -> Void = { if !done { done = true; continuation.resume(returning: $0) } }
            WebKitPrivate.doAfterNextPresentationUpdate(webView) { once(now() - start) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { MainActor.assumeIsolated { once(nil) } }
        }
        let frames = try? await webView.callAsyncJavaScript(
            "const t = performance.now(); await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))); return performance.now() - t",
            arguments: [:], in: nil, contentWorld: .defaultClient)
        let framesMs = now() - start
        result(["metric": "switchBack", "label": label, "url": tab.url?.host ?? "", "switchMs": switchMs, "presentedMs": presented ?? -1,
                "twoFramesMs": frames == nil ? -1 : framesMs])
    }

    /// Selects a sleeping `tab`: until its page has content again (`renderMs`) and has loaded (`loadMs`).
    static func wake(_ tab: Tab, label: String, _ controller: BrowserWindowController) async {
        let slept = !tab.isLive
        let start = now()
        controller.model.select(tab)
        for _ in 0..<50 where tab.webView == nil { await sleep(0.02) }
        let ok = await waitLoad(tab.webView, timeout: 15)
        let load = now() - start
        result(["metric": "wake", "label": label, "url": tab.url?.host ?? "", "slept": slept, "ok": ok,
                "renderMs": renderTime(tab.webView, since: start) ?? -1, "loadMs": load])
    }

    /// New tab, new window, preset switch, kite:// pages and a page load in a new tab.
    private static func runUI(_ app: AppDelegate, _ controller: BrowserWindowController) async {
        let model = controller.model
        let page = ProcessInfo.processInfo.environment["KITE_BENCH_PAGE"].flatMap(URL.init(string:))
        for preset in [Interface.arc, .brave] {
            let switchTime = await measure(controller.window) { Preferences.shared.interface = preset }
            result(["metric": "presetSwitch", "preset": preset.rawValue, "ms": switchTime])
            await sleep(0.4)
            let before = Set(model.allTabs.map(ObjectIdentifier.init))
            for _ in 0..<3 {
                let time = await measure(controller.window) { controller.newTab(nil) }
                result(["metric": "newTab", "preset": preset.rawValue, "ms": time])
                controller.dismissCommandBar(restoreFocus: false)   // Arc: ⌘T opens the command bar
                await sleep(0.3)
            }
            for tab in model.allTabs where !before.contains(ObjectIdentifier(tab)) { model.close(tab) }
            await sleep(0.4)
            for _ in 0..<3 {
                let time = await measure(nil) { app.newWindow(nil) }
                result(["metric": "newWindow", "preset": preset.rawValue, "ms": time])
                await sleep(0.4)
                app.windows.last.flatMap { $0 === controller ? nil : $0 }?.window?.close()
                await sleep(0.4)
            }
        }
        // Preset is Brave again: kite:// pages open in tabs there.
        if let page {
            for run in 0..<3 {
                let tab = model.newTab(url: nil)
                controller.chrome.focusAddressBar()
                await sleep(0.2)
                // A keystroke in the address bar, as the user would type the address.
                if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                windowNumber: controller.window?.windowNumber ?? 0, context: nil,
                                                characters: "l", charactersIgnoringModifiers: "l", isARepeat: false, keyCode: 37) {
                    controller.window?.sendEvent(event)
                }
                await sleep(0.5)
                // Each load uses a fresh URL, so neither the memory cache nor the page cache serve it.
                let url = URL(string: page.absoluteString + (page.query == nil ? "?" : "&") + "r=\(run)")!
                let start = now()
                controller.open(url)
                let ok = await waitLoad(tab.webView)
                result(["metric": "newTabPageLoad", "ms": now() - start, "ok": ok])
                await sleep(0.5)
                model.close(tab)
                await sleep(0.5)
            }
        }
        for page in ["history", "bookmarks", "downloads", "about", "history"] {
            let tab = model.newTab(url: nil)
            controller.chrome.focusAddressBar()
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                            windowNumber: controller.window?.windowNumber ?? 0, context: nil,
                                            characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40) {
                controller.window?.sendEvent(event)   // typed, as "kite://…" would be
            }
            await sleep(0.4)
            let start = now()
            controller.open(URL(string: "kite://\(page)")!)
            let ok = await waitLoad(tab.webView)
            result(["metric": "internalPage", "page": page, "ms": now() - start, "ok": ok])
            await sleep(0.4)
            model.close(tab)
            await sleep(0.4)
        }
    }

    /// Everyday navigations on the harness's local pages (no network noise), each timed
    /// to the first visually non-empty layout and to `load`: a typed address (same site and
    /// another site), a link click, back, forward, reload, and a new tab with a typed address.
    private static func runLoads(_ controller: BrowserWindowController) async {
        guard let page = ProcessInfo.processInfo.environment["KITE_BENCH_PAGE"].flatMap(URLComponents.init(string:)) else { return }
        let model = controller.model
        let rounds = Int(ProcessInfo.processInfo.environment["KITE_BENCH_ROUNDS"] ?? "") ?? 5
        var serial = 0
        /// A fresh page (never cached) on `host`.
        func freshURL(host: String) -> URL {
            serial += 1
            var components = page
            components.host = host
            components.path += "-\(serial)"
            return components.url!
        }
        func record(_ action: String, _ webView: WKWebView?, start: Double, ok: Bool) async {
            let elapsed = now() - start
            let timing = await navigationTiming(webView)
            var fields: [String: Any] = ["metric": "load", "action": action, "ok": ok, "ms": elapsed, "nav": timing]
            if let render = renderTime(webView, since: start) { fields["render"] = render }
            result(fields)
        }
        guard let tab = model.selectedTab else { return }
        for _ in 0..<rounds {
            // A site never visited in this run (`n<k>.localhost`), after a pause as a user would
            // make: no process of that site exists, so WebKit needs a new one (prewarmed or not).
            await sleep(1.5)
            let pool = tab.webView?.configuration.value(forKey: "processPool") as? NSObject
            let prewarmed = (pool?.value(forKey: "_hasPrewarmedWebProcess") as? Bool) ?? false
            var start = now()
            controller.open(freshURL(host: "n\(serial + 1).localhost"))
            let newSiteOK = await waitLoad(tab.webView)
            await record("typed (new site)", tab.webView, start: start, ok: newSiteOK)
            result(["metric": "prewarm", "ready": prewarmed])
            await sleep(0.5)
            guard let webView = tab.webView else { return }
            let host = webView.url?.host ?? "127.0.0.1"
            let other = host == "127.0.0.1" ? "localhost" : "127.0.0.1"
            start = now()
            controller.open(freshURL(host: host))
            await record("typed (same site)", webView, start: start, ok: await waitLoad(webView))
            await sleep(0.5)
            start = now()
            controller.open(freshURL(host: other))
            await record("typed (other site)", tab.webView, start: start, ok: await waitLoad(tab.webView))
            await sleep(0.5)

            guard let current = tab.webView else { return }
            start = now()
            clickNextLink(current)
            await record("link click", current, start: start, ok: await waitLoad(current))
            await sleep(0.5)
            start = now()
            current.goBack()
            await record("back", current, start: start, ok: await waitLoad(current, timeout: 10))
            await sleep(0.5)
            start = now()
            current.goForward()
            await record("forward", current, start: start, ok: await waitLoad(current, timeout: 10))
            await sleep(0.5)
            start = now()
            current.reload()
            await record("reload", current, start: start, ok: await waitLoad(current))
            await sleep(0.5)
            // A new tab: ⌘T, a keystroke in the address bar (the spare web view starts), the address.
            let fresh = model.newTab(url: nil)
            controller.chrome.focusAddressBar()
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                            windowNumber: controller.window?.windowNumber ?? 0, context: nil,
                                            characters: "l", charactersIgnoringModifiers: "l", isARepeat: false, keyCode: 37) {
                controller.window?.sendEvent(event)
            }
            await sleep(0.5)
            start = now()
            controller.open(freshURL(host: other))
            await record("new tab", fresh.webView, start: start, ok: await waitLoad(fresh.webView))
            await sleep(0.5)
            model.close(fresh)
            model.select(tab)
            await sleep(0.5)
        }
    }

    /// What the user sees after everyday navigations, from the window server's frames of the
    /// (off-screen) window (BenchFrameSampler): input → first change of the window (chrome
    /// feedback) and of the page area, → first content, → visually complete, and blank /
    /// white-flash time in between. Local pages (KITE_BENCH_PAGE; the harness can delay each
    /// document to stand in for the network); `-KiteAppearance dark` for dark mode.
    private static func runPerceived(_ controller: BrowserWindowController) async {
        guard let page = ProcessInfo.processInfo.environment["KITE_BENCH_PAGE"].flatMap(URLComponents.init(string:)),
              let window = controller.window else { return }
        let model = controller.model
        let rounds = Int(ProcessInfo.processInfo.environment["KITE_BENCH_ROUNDS"] ?? "") ?? 4
        let only = ProcessInfo.processInfo.environment["KITE_BENCH_ACTIONS"].map { Set($0.split(separator: "|").map(String.init)) }
        var serial = 0
        func freshURL(host: String) -> URL {
            serial += 1
            var components = page
            components.host = host
            components.path += "-p\(serial)"
            return components.url!
        }
        /// Runs `action`, samples frames until its page loaded and settled, and records what was seen.
        func observe(_ name: String, settle: Double = 0.9, _ action: () -> WKWebView?) async {
            if let only, !only.contains(name) { return }
            guard let sampler = BenchFrameSampler(window: window, page: controller.webContainer) else { return }
            sampler.start()
            await sleep(0.15)
            let start = now()
            let webView = action()
            var ok = true
            if let webView, webView.isLoading { ok = await waitLoad(webView, timeout: 15) }
            await sleep(settle)
            let frames = sampler.stop()
            var fields = BenchFrameSampler.analyze(frames, start: start)
            fields["metric"] = "perceived"
            fields["action"] = name
            fields["ok"] = ok
            if let render = renderTime(webView, since: start) { fields["render"] = render }
            result(fields)
        }
        guard let tab = model.selectedTab else { return }
        _ = await waitLoad(tab.webView, timeout: 10)
        for _ in 0..<rounds {
            await sleep(0.8)
            guard let webView = tab.webView else { return }
            let host = webView.url?.host ?? "127.0.0.1"
            let other = host == "127.0.0.1" ? "localhost" : "127.0.0.1"
            await observe("typed (other site)") { controller.open(freshURL(host: other)); return tab.webView }
            // A never-visited site (`n<k>.localhost`: no process of it exists).
            await sleep(0.9)
            await observe("typed (new site)") { controller.open(freshURL(host: "n\(serial + 1).localhost")); return tab.webView }
            await observe("typed (same site)") { controller.open(freshURL(host: tab.webView?.url?.host ?? host)); return tab.webView }
            await observe("link click") { if let current = tab.webView { clickNextLink(current) }; return tab.webView }
            await observe("back") { tab.goBack(); return tab.webView }
            await observe("forward") { tab.goForward(); return tab.webView }
            // Back after the back/forward cache was dropped (TabLifecycle does after a few minutes).
            if let current = tab.webView { WebKitPrivate.clearBackForwardCache(current) }
            await observe("back (no cache)") { tab.goBack(); return tab.webView }
            await observe("forward (no cache)") { tab.goForward(); return tab.webView }
            await observe("reload") { tab.reload(); return tab.webView }

            // ⌘-click a link (a background tab, through the navigation policy), read on for a
            // moment, then switch to it.
            let existing = Set(model.allTabs.map(ObjectIdentifier.init))
            if let current = tab.webView { await commandClickNextLink(current, in: window) }
            var background: Tab?
            for _ in 0..<100 where background == nil {
                await sleep(0.02)
                background = model.allTabs.first { !existing.contains(ObjectIdentifier($0)) }
            }
            if let background {
                await sleep(2.5)
                await observe("switch to ⌘-clicked tab") { model.select(background); return background.webView }
                model.select(tab)
                model.close(background)
                await sleep(0.4)
            }

            // A tab that slept (TabLifecycle) or was restored from the session, selected again.
            let slept = model.newTab(url: freshURL(host: other))
            _ = await waitLoad(slept.webView, timeout: 10)
            await sleep(0.3)
            model.select(tab)
            await sleep(0.5)
            slept.discard()
            await sleep(1.0)
            await observe("select slept tab") { model.select(slept); return slept.webView }
            model.select(tab)
            model.close(slept)
            await sleep(0.4)

            // The same, with the pointer resting on the tab for 250 ms before the click (the
            // strip's hover hook, where the build has one: `KiteBenchHooks.hoverTab:`).
            let hovered = model.newTab(url: freshURL(host: other))
            _ = await waitLoad(hovered.webView, timeout: 10)
            await sleep(0.3)
            model.select(tab)
            await sleep(0.5)
            hovered.discard()
            await sleep(1.0)
            let hooks = NSClassFromString("KiteBenchHooks") as? NSObject.Type
            let hover = NSSelectorFromString("hoverTab:")
            if hooks?.responds(to: hover) == true { _ = hooks?.perform(hover, with: hovered) }
            await sleep(0.25)
            await observe("select slept tab, hovered") { model.select(hovered); return hovered.webView }
            if hooks?.responds(to: hover) == true { _ = hooks?.perform(hover, with: nil) }
            model.select(tab)
            model.close(hovered)
            await sleep(0.4)

            // A live tab (the reference: nothing to load).
            let live = model.newTab(url: freshURL(host: other))
            _ = await waitLoad(live.webView, timeout: 10)
            await sleep(0.3)
            model.select(tab)
            await sleep(0.5)
            await observe("select live tab", settle: 0.5) { model.select(live); return nil }
            model.select(tab)
            model.close(live)
            await sleep(0.4)

            // ⌘T, a keystroke, then the address.
            let fresh = model.newTab(url: nil)
            controller.chrome.focusAddressBar()
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil,
                                            characters: "l", charactersIgnoringModifiers: "l", isARepeat: false, keyCode: 37) {
                window.sendEvent(event)
            }
            await sleep(0.5)
            await observe("new tab, typed") { controller.open(freshURL(host: other)); return fresh.webView }
            model.select(tab)
            model.close(fresh)
            await sleep(0.4)
        }
    }

    /// Gives every tab a back list (two more pages, `<path>-h1`, `<path>-h2`) and selects
    /// the first tab, for a saved session that restores like a real one (KITE_BENCH_SESSION).
    private static func runHistory(_ controller: BrowserWindowController) async {
        let model = controller.model
        for tab in model.stripTabs {
            model.select(tab)
            _ = await waitLoad(tab.webView)
            for step in 1...2 {
                guard let current = tab.webView?.url, var components = URLComponents(url: current, resolvingAgainstBaseURL: false)
                else { break }
                components.path = components.path.replacingOccurrences(of: "-h\(step - 1)", with: "") + "-h\(step)"
                tab.load(components.url!)
                _ = await waitLoad(tab.webView)
            }
        }
        if let first = model.stripTabs.first { model.select(first) }
        await sleep(1)
    }

    /// ⌘-clicks the test page's `#next` link with real mouse events (WebKit's own click path,
    /// as ShortcutSelfTest does: the off-screen window is never key, so the events go to the
    /// view under the point). The link covers the page's top-left corner meanwhile.
    private static func commandClickNextLink(_ webView: WKWebView, in window: NSWindow) async {
        _ = try? await webView.evaluateJavaScript("""
            (() => { const a = document.getElementById('next');
              a.style.cssText = 'position:fixed;left:0;top:0;width:60px;height:60px;z-index:9;display:block'; return 1 })()
            """)
        await sleep(0.1)
        let point = webView.convert(NSPoint(x: 30, y: webView.isFlipped ? 30 : webView.bounds.height - 30), to: nil)
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        let hit = window.contentView.flatMap { $0.hitTest($0.convert(point, from: nil)) } ?? webView
        if let down = event(.leftMouseDown), let up = event(.leftMouseUp) {
            hit.mouseDown(with: down)
            hit.mouseUp(with: up)
        }
        await sleep(0.1)
        _ = try? await webView.evaluateJavaScript("document.getElementById('next').style.cssText = ''; 1")
    }

    /// Clicks the test page's `#next` link (a link activation, as the user's click would be).
    static func clickNextLink(_ webView: WKWebView) {
        webView.evaluateJavaScript("document.getElementById('next').click()", completionHandler: nil)
    }

    /// Real sites, one after another in the selected tab: a cold pass, then a warm one.
    private static func runSites(_ controller: BrowserWindowController) async {
        let sites = (ProcessInfo.processInfo.environment["KITE_BENCH_SITES"] ?? "")
            .split(separator: " ").compactMap { URL(string: String($0)) }
        guard let tab = controller.model.selectedTab else { return }
        for pass in 1...2 {
            for site in sites {
                let start = now()
                // The address bar's path: the tab's web view goes into the window, so the page is
                // `visible` and renders, as for a user. (`tab.load` on the new-tab page left the web
                // view detached: the page was `hidden` and never painted; numbers before 3 Dec 2026.)
                controller.open(site)
                for _ in 0..<100 where tab.webView == nil { await sleep(0.005) }
                let ok = await waitLoad(tab.webView, timeout: 45, site: site)
                let elapsed = now() - start
                let render = renderTime(tab.webView, since: start)
                let timing = await navigationTiming(tab.webView)
                let visibility = (try? await tab.webView?.evaluateJavaScript("document.visibilityState")) as? String ?? ""
                result(["metric": "site", "pass": pass, "url": site.absoluteString, "ok": ok, "ms": elapsed, "nav": timing,
                        "render": render ?? -1, "visibility": visibility,
                        "final": tab.webView?.url?.absoluteString ?? "", "error": ok ? "" : (lastError ?? "timeout")])
                lastError = nil
                await sleep(2)
            }
        }
    }

    /// Links hovered on real pages (KITE_BENCH_SITES; needs KITE_BENCH_PREDICT=1): what a glance costs that is never
    /// clicked (CPU and memory of the hidden page's process as the pointer leaves), and how soon a link hovered for
    /// KITE_BENCH_DWELLS ms and then clicked shows its first content.
    private static func runHovers(_ controller: BrowserWindowController) async {
        let environment = ProcessInfo.processInfo.environment
        let sites = (environment["KITE_BENCH_SITES"] ?? "").split(separator: " ").compactMap { URL(string: String($0)) }
        let dwells = (environment["KITE_BENCH_DWELLS"] ?? "80 150 300 600").split(separator: " ").compactMap { Double($0) }
        let glances = (environment["KITE_BENCH_GLANCES"] ?? "120 120 120 250 250").split(separator: " ").compactMap { Double($0) }
        let links = """
        (() => { const seen = new Set(), out = [];
          for (const a of document.querySelectorAll('a[href]')) {
            const u = new URL(a.href, location.href);
            if (u.host !== location.host || u.search || u.hash || u.pathname.length < 12 || u.pathname === location.pathname || seen.has(u.pathname) || /:|\\.(jpg|png|svg|pdf)$/i.test(u.pathname)) continue;
            const r = a.getBoundingClientRect(); if (r.width < 20 || r.height < 8 || a.target) continue;
            const x = r.x + Math.min(r.width / 2, 30), y = r.y + scrollY + r.height / 2; if (y > 4000) continue;
            if (r.bottom < innerHeight && r.top > 0 && !a.contains(document.elementFromPoint(x, r.y + r.height / 2))) continue;
            seen.add(u.pathname); out.push([a.href, x, y]); if (out.length >= 40) break; }
          return JSON.stringify(out); })()
        """
        guard let tab = controller.model.selectedTab else { return }
        result(["metric": "hoverSetup", "mode": "\(Predict.mode)", "allowed": Predict.allowed, "visible": controller.window?.isVisible ?? false])
        for site in sites {
            controller.open(site)
            for _ in 0..<100 where tab.webView == nil { await sleep(0.005) }
            _ = await waitLoad(tab.webView, timeout: 30, site: site)
            await sleep(2.5)
            guard let source = tab.webView, let text = try? await source.evaluateJavaScript(links) as? String,
                  let found = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[Any]] else { continue }
            let targets = found.compactMap { row -> (url: URL, x: Double, y: Double)? in
                guard let href = row[0] as? String, let url = URL(string: href), let x = row[1] as? Double, let y = row[2] as? Double else { return nil }
                return (url, x, y)
            }
            guard targets.count >= glances.count + dwells.count else { result(["metric": "hoverSkipped", "url": site.absoluteString, "links": targets.count]); continue }
            for (index, glance) in glances.enumerated() {
                let target = targets[index]
                let sourceProcess = TaskManager.webProcessID(source), sourceBefore = sourceProcess.flatMap(TaskManager.usage(of:))
                tab.hoveredLink = target.url
                tab.preloadableLink = target.url
                Preconnect.hover(target.url, in: source, of: tab)
                await sleep(Preconnect.hoverDelay + glance / 1000)
                let hidden = Preloader.instance?.pages.first { $0.url == target.url }?.host.webView
                let process = hidden.flatMap(TaskManager.webProcessID), usage = process.flatMap(TaskManager.usage(of:))
                // In the source page's own process: only what the glance added to it.
                let shared = process != nil && process == sourceProcess
                let cpu = Double(usage?.cpu ?? 0) - (shared ? Double(sourceBefore?.cpu ?? 0) : 0)
                let bytes = Double(usage?.footprint ?? 0) - (shared ? Double(sourceBefore?.footprint ?? 0) : 0)
                result(["metric": "glance", "site": site.host ?? "", "ms": glance, "loading": hidden != nil, "shared": shared,
                        "cpu": cpu / 1e6, "mb": bytes / 1_048_576])
                Preconnect.hover(nil, in: source, of: tab)
                await sleep(0.5)
            }
            for (index, dwell) in dwells.enumerated() {
                let target = targets[glances.count + index]
                guard let view = tab.webView else { break }
                let top = max(0, target.y - 300)
                let place = (try? await view.evaluateJavaScript("window.scrollTo(0, \(top)); JSON.stringify([innerWidth, scrollY])")) as? String ?? ""
                let numbers = (try? JSONSerialization.jsonObject(with: Data(place.utf8))) as? [Double] ?? [0, 0]
                await sleep(0.4)
                let point = AgentInput.windowPoint(view, css: CGPoint(x: target.x, y: target.y - numbers[1]), viewportWidth: numbers[0])
                AgentInput.move(view, to: point)
                tab.hoveredLink = target.url
                tab.preloadableLink = target.url
                Preconnect.hover(target.url, in: view, of: tab)
                await sleep(dwell / 1000)
                let hidden = Preloader.instance?.pages.first { $0.url == target.url }?.host.webView
                let clicked = now()
                AgentInput.click(view, at: point)
                var shown: Double?
                while now() - clicked < 8000 {
                    if let current = tab.webView, current !== view || tab.committedURL != source.url, tab.committedURL?.path == target.url.path, tab.layoutAt != nil {
                        shown = now() - clicked; break
                    }
                    await sleep(0.002)
                }
                result(["metric": "hoverClick", "site": site.host ?? "", "dwell": dwell, "ms": shown ?? -1, "adopted": hidden != nil && tab.webView === hidden,
                        "at": shown == nil ? "\(tab.committedURL?.absoluteString ?? "nil") want \(target.url.absoluteString) point \(point) layout \(tab.layoutAt ?? -1) tabs \(controller.model.allTabs.count)" : ""])
                await sleep(0.8)
                controller.open(site)
                _ = await waitLoad(tab.webView, timeout: 30, site: site)
                await sleep(1.5)
            }
        }
    }

    /// Real sites as tabs of one window, each opened in front and loaded before the next
    /// (the memory of N real tabs; KITE_BENCH_SITES).
    private static func runTabs(_ controller: BrowserWindowController) async {
        let sites = (ProcessInfo.processInfo.environment["KITE_BENCH_SITES"] ?? "")
            .split(separator: " ").compactMap { URL(string: String($0)) }
        for (index, site) in sites.enumerated() {
            let start = now()
            let tab: Tab
            if index == 0, let first = controller.model.selectedTab {
                tab = first
                tab.load(site)
            } else {
                tab = controller.model.newTab(url: site)   // in front: the window makes its web view and loads it
            }
            for _ in 0..<50 where tab.webView == nil { await sleep(0.02) }
            let ok = await waitLoad(tab.webView, timeout: 30, site: site)
            result(["metric": "tab", "url": site.absoluteString, "ok": ok, "ms": now() - start])
            await sleep(2)
        }
    }

    /// Address-bar / hover speculation: each site is loaded once, 0.8 s after either no hint,
    /// a preconnect in the tab's session, or a DNS-only hint (the new-tab-page case);
    /// KITE_BENCH_PARITY rotates which site gets which across launches.
    private static func runPreconnect(_ controller: BrowserWindowController) async {
        let sites = (ProcessInfo.processInfo.environment["KITE_BENCH_SITES"] ?? "")
            .split(separator: " ").compactMap { URL(string: String($0)) }
        let parity = Int(ProcessInfo.processInfo.environment["KITE_BENCH_PARITY"] ?? "0") ?? 0
        guard let tab = controller.model.selectedTab else { return }
        for (index, site) in sites.enumerated() {
            let mode = ["none", "preconnect", "dns"][(index + parity) % 3]
            if mode == "preconnect" { Preconnect.hint(site, webView: tab.webView) }
            if mode == "dns" {   // what an app-process lookup alone would buy (not used by Kite)
                let host = site.host ?? ""
                DispatchQueue.global(qos: .utility).async {
                    var result: UnsafeMutablePointer<addrinfo>?
                    if getaddrinfo(host, nil, nil, &result) == 0, let result { freeaddrinfo(result) }
                }
            }
            await sleep(0.8)
            let start = now()
            tab.load(site)
            let ok = await waitLoad(tab.webView, timeout: 45, site: site)
            let elapsed = now() - start
            let timing = await navigationTiming(tab.webView)
            result(["metric": "preconnect", "mode": mode, "url": site.absoluteString, "ok": ok, "ms": elapsed, "nav": timing])
            await sleep(1.5)
        }
    }

    /// Input → committed frame for the everyday shortcuts and typing, in every preset.
    /// Events go through the same path as real ones: NSApp.sendEvent when the window
    /// can be key, else the window's key equivalents, the menu bar, then its first responder.
    private static func runInput(_ controller: BrowserWindowController) async {
        guard let window = controller.window,
              let page = ProcessInfo.processInfo.environment["KITE_BENCH_PAGE"].flatMap(URL.init(string:)) else { return }
        let model = controller.model
        // Never makeKey/activate: bench windows must not take focus from the user.
        installResendHook(window)
        result(["metric": "inputSetup", "keyWindow": NSApp.keyWindow === window])
        func pageURL(_ n: Int) -> URL { URL(string: page.absoluteString + (page.query == nil ? "?" : "&") + "t=\(n)")! }
        // KITE_BENCH_INPUT_ONLY=<preset>:<action> repeats one action (typing, sidebar) for profiling.
        let only = ProcessInfo.processInfo.environment["KITE_BENCH_INPUT_ONLY"]?.split(separator: ":").map(String.init)
        for preset in [Interface.brave, .arc] where only == nil || only?.first == preset.rawValue {
            Preferences.shared.interface = preset
            await sleep(0.6)
            // Four loaded tabs to switch between.
            for tab in model.allTabs.dropFirst() { model.close(tab) }
            await sleep(0.3)
            for n in 1...3 {
                let tab = model.newTab(url: pageURL(n))
                _ = await waitLoad(tab.webView)
            }
            if let first = model.stripTabs.first { model.select(first) }
            await sleep(0.8)
            func run(_ name: String, _ event: NSEvent?, settle: Double = 0.25) async {
                guard let event else { result(["metric": "input", "action": name, "preset": preset.rawValue, "missing": true]); return }
                let start = now()
                let viaPage = dispatch(event, in: window)
                // A web view first responder sent the shortcut to its page; AppKit gets it back when the page declines.
                let resent = viaPage ? await waitResend(timeout: 3) : true
                flush()
                await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
                flush()
                result(["metric": "input", "action": name, "preset": preset.rawValue, "ms": now() - start, "viaPage": viaPage,
                        "ok": resent, "field": (window.firstResponder as? NSTextView)?.string ?? ""])
                await sleep(settle)
            }
            if let only, only.count > 1 {
                Bench.mark("profileStart")
                for _ in 0..<40 {
                    if only[1] == "type" {
                        await run("focusAddress ⌘L", menuKey(#selector(BrowserWindowController.openLocation(_:)), window), settle: 0.05)
                        for character in "localhost" { await run("type", key(String(character), code: 0, window), settle: 0.01) }
                        await run("escape", key("\u{1b}", code: 53, window), settle: 0.01)
                        await run("escape", key("\u{1b}", code: 53, window), settle: 0.01)
                        window.makeFirstResponder(model.selectedTab?.webView)
                    } else if only[1] == "sidebar" {
                        _ = await measure(window) { NSApp.sendAction(#selector(BrowserWindowController.toggleSidebar(_:)), to: controller, from: nil) }
                    } else if only[1] == "newtab" {
                        await run("newTab ⌘T", menuKey(#selector(BrowserWindowController.newTab(_:)), window), settle: 0.05)
                        await run("closeTab ⌘W", menuKey(#selector(BrowserWindowController.closeTab(_:)), window), settle: 0.05)
                    } else if only[1] == "preset" {   // to the next preset and back
                        _ = await measure(window) { Preferences.shared.interface = preset.next }
                        _ = await measure(window) { Preferences.shared.interface = preset }
                    } else if only[1] == "switch" {
                        await run("selectTab ⌘2", menuKey(#selector(BrowserWindowController.selectTabNumber(_:)), tag: 2, window), settle: 0.02)
                        await run("selectTab ⌘1", menuKey(#selector(BrowserWindowController.selectTabNumber(_:)), tag: 1, window), settle: 0.02)
                    }
                }
                Bench.mark("profileEnd")
                continue
            }
            for number in [2, 3, 4, 1, 3, 1] {
                await run("selectTab ⌘\(number)", menuKey(#selector(BrowserWindowController.selectTabNumber(_:)), tag: number, window))
            }
            for _ in 0..<3 { await run("nextTab", menuKey(#selector(BrowserWindowController.nextTab(_:)), window)) }
            for _ in 0..<3 {
                await run("newTab ⌘T", menuKey(#selector(BrowserWindowController.newTab(_:)), window), settle: 0.4)
                if preset == .arc { await run("escape", key("\u{1b}", code: 53, window)) }   // Arc: the command bar
                else { await run("closeTab ⌘W", menuKey(#selector(BrowserWindowController.closeTab(_:)), window), settle: 0.4) }
            }
            for _ in 0..<3 {
                await run("focusAddress ⌘L", menuKey(#selector(BrowserWindowController.openLocation(_:)), window))
                for character in "localhost" { await run("type", key(String(character), code: 0, window), settle: 0.05) }
                await sleep(0.3)
                await run("escape", key("\u{1b}", code: 53, window))
                await run("escape", key("\u{1b}", code: 53, window))
                window.makeFirstResponder(model.selectedTab?.webView)
            }
            for _ in 0..<3 {
                await run("commandBar ⌘K", menuKey(#selector(BrowserWindowController.openCommandBar(_:)), window), settle: 0.3)
                await run("escape", key("\u{1b}", code: 53, window))
                window.makeFirstResponder(model.selectedTab?.webView)
            }
            for _ in 0..<4 {
                let selector = #selector(BrowserWindowController.toggleSidebar(_:))
                if let event = menuKey(selector, window) { await run("toggleSidebar", event, settle: 0.5); continue }
                // No shortcut in this preset: the menu command itself.
                let time = await measure(window) { NSApp.sendAction(selector, to: controller, from: nil) }
                result(["metric": "input", "action": "toggleSidebar (menu)", "preset": preset.rawValue, "ms": time])
                await sleep(0.5)
            }
            // Shortcuts while the page on screen keeps its main thread busy (heavy web apps).
            if let busy = ProcessInfo.processInfo.environment["KITE_BENCH_BUSY_PAGE"].flatMap(URL.init(string:)) {
                let tab = model.newTab(url: busy)
                _ = await waitLoad(tab.webView)
                await sleep(1)
                window.makeFirstResponder(tab.webView)
                let number = (model.stripTabs.firstIndex(of: tab) ?? 0) + 1
                for _ in 0..<4 {
                    await run("busyPage: selectTab", menuKey(#selector(BrowserWindowController.selectTabNumber(_:)), tag: 1, window), settle: 0.3)
                    model.select(tab)
                    await sleep(0.3)
                    window.makeFirstResponder(tab.webView)
                    if number > 9 { break }
                }
                for _ in 0..<3 {
                    await run("busyPage: newTab ⌘T", menuKey(#selector(BrowserWindowController.newTab(_:)), window), settle: 0.4)
                    if preset == .arc { await run("escape", key("\u{1b}", code: 53, window)) }
                    else if let fresh = model.selectedTab, fresh !== tab { model.close(fresh) }
                    model.select(tab)
                    await sleep(0.3)
                    window.makeFirstResponder(tab.webView)
                }
                model.close(tab)
                await sleep(0.3)
            }
            // Back/forward between two pages of one tab (the back/forward cache should serve them).
            if let tab = model.selectedTab, let webView = tab.webView {
                controller.open(pageURL(10))
                _ = await waitLoad(webView)
                await sleep(0.5)
                for _ in 0..<3 {
                    for (name, selector) in [("back ⌘[", #selector(BrowserWindowController.goBack(_:))),
                                             ("forward ⌘]", #selector(BrowserWindowController.goForward(_:)))] {
                        guard let event = menuKey(selector, window) else { continue }
                        let start = now()
                        dispatch(event, in: window)
                        let ok = await waitLoad(webView, timeout: 10)
                        flush()
                        let usedCache = (webView.value(forKey: "_isUsingBackForwardCache") as? Bool) ?? false
                        result(["metric": "input", "action": name, "preset": preset.rawValue, "ms": now() - start, "ok": ok,
                                "bfcache": usedCache])
                        await sleep(0.5)
                    }
                }
            }
        }
    }

    /// The owner's real setup: 20 tabs (8 loaded, 12 not yet, as after a restore), 4
    /// colour-coded groups, 2 spaces, in both layouts. Every interaction is timed from its
    /// event to the frame committed (as runInput), clicks through real mouse events on the
    /// tab views; tab switches also record when the shown page's next frame is committed
    /// by WebKit (`pageFrame`). KITE_BENCH_INTERACT_ONLY=<preset>:<action> repeats one
    /// action 60× for `sample`.
    private static func runInteract(_ app: AppDelegate, _ controller: BrowserWindowController) async {
        // A background app may get the efficiency cores for a whole launch: times double at random.
        // The app a user clicks in gets the fast ones.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "benchmark")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        guard let window = controller.window,
              let page = ProcessInfo.processInfo.environment["KITE_BENCH_PAGE"].flatMap(URL.init(string:)) else { return }
        let model = controller.model
        installResendHook(window)
        func pageURL(_ n: Int) -> URL { URL(string: page.absoluteString + (page.query == nil ? "?" : "&") + "t=\(n)")! }
        let only = ProcessInfo.processInfo.environment["KITE_BENCH_INTERACT_ONLY"]?.split(separator: ":").map(String.init)
        let rounds = Int(ProcessInfo.processInfo.environment["KITE_BENCH_INTERACT_ROUNDS"] ?? "") ?? 1
        // KITE_BENCH_INTERACT_SCALE="tabs=300,groups=10,spaces=5,bookmarks=1000,history=10000": a heavy
        // user's window (any part may be left out). The added tabs aren't loaded, as after a restore.
        let scale = Dictionary(uniqueKeysWithValues: (ProcessInfo.processInfo.environment["KITE_BENCH_INTERACT_SCALE"] ?? "")
            .split(separator: ",").compactMap { part -> (String, Int)? in
                let pair = part.split(separator: "=")
                return pair.count == 2 ? Int(pair[1]).map { (String(pair[0]), $0) } : nil
            })
        if let count = scale["bookmarks"] {
            _ = BookmarkStore.shared.importHTML((0..<count).map {
                "<DT><A HREF=\"https://bookmark\($0).example/a/page-\($0)\">Bookmark number \($0)</A>"
            }.joined(separator: "\n"))
        }
        if let count = scale["history"] {
            for n in 0..<count {
                guard let url = URL(string: "https://site\(n % 700).example/articles/\(n)") else { continue }
                HistoryStore.shared.recordVisit(url: url, title: "Visited page \(n) about topic \(n % 97)")
            }
        }
        // Second space (Arc ⌥⌘→ / Tab ▸ spaces), with three tabs of its own.
        if model.spaces.count < 2 {
            model.addSpace(name: "Work", icon: "briefcase.fill")
            model.selectSpace(at: 1)
            for n in 0..<3 { model.newTab(url: pageURL(200 + n), select: n == 0) }
            for n in 2..<max(2, scale["spaces"] ?? 2) {
                model.addSpace(name: "Space \(n + 1)", icon: "star.fill")
                model.selectSpace(at: n)
                for k in 0..<3 { model.newTab(url: pageURL(1000 + n * 10 + k), select: false) }
            }
            model.selectSpace(at: 0)
        }
        // "both:<action>": both layouts in one launch.
        for preset in [Interface.arc, .brave] where only == nil || only?.first == preset.rawValue || only?.first == "both" {
            Preferences.shared.interface = preset
            await sleep(0.6)
            for tab in model.currentSpace.tabs.dropFirst() { model.close(tab) }
            for group in model.groups { model.ungroup(group) }
            await sleep(0.3)
            // 20 tabs: the first 8 loaded, the rest lazy (no web view until selected).
            var tabs: [Tab] = model.currentSpace.tabs
            for n in 1..<20 {
                let tab = model.newTab(url: pageURL(n), select: n < 8)
                if n < 8 { _ = await waitLoad(tab.webView) }
                tabs.append(tab)
            }
            for n in 20..<max(20, scale["tabs"] ?? 20) { model.newTab(url: pageURL(n + 2000), select: false) }
            if let first = tabs.first { model.select(first) }
            // Groups: tabs 2–5, 7–10, 12–14, 16–18 (colour-coded, like the owner's).
            let colors: [TabGroupColor] = [.blue, .red, .green, .purple]
            for (i, range) in [2...5, 7...10, 12...14, 16...18].enumerated() {
                model.createGroup(with: Array(tabs[range]), title: ["Dev", "News", "Shop", "Read"][i], color: colors[i])
            }
            let more = model.currentSpace.tabs.filter { tab in !tabs.contains { $0 === tab } }
            for n in 4..<max(4, scale["groups"] ?? 4) where (n - 4) * 6 + 4 <= more.count {
                model.createGroup(with: Array(more[(n - 4) * 6 ..< (n - 4) * 6 + 4]), title: "Group \(n + 1)", color: colors[n % 4])
            }
            model.groupsDidChange()
            await sleep(1.0)
            let groups = model.groups
            let live = tabs.prefix(8).filter { model.group(for: $0)?.isCollapsed != true }

            /// How late the main thread woke from the pause after an event: the longest work the
            /// interaction left behind (a hitch that would delay the next key or frame).
            /// `cpu`: all of the main thread's work since the event, so what moved past the frame still counts.
            func settleAndMeasureStall(_ name: String, _ settle: Double, _ work: Work) async {
                let wake = now() + settle * 1000
                // No timer tolerance: lateness is then the main thread being busy, not timer slack.
                try? await Task.sleep(for: .milliseconds(Int(settle * 1000)), tolerance: .zero)
                result(["metric": "stall", "action": name, "preset": preset.rawValue, "ms": max(0, now() - wake), "cpu": work.mainThread])
            }
            func record(_ name: String, _ ms: Double, extra: [String: Any] = [:]) {
                var fields: [String: Any] = ["metric": "interact", "action": name, "preset": preset.rawValue, "ms": ms]
                fields.merge(extra) { a, _ in a }
                result(fields)
            }
            /// Event → frame committed; then (optionally) the page's own next frame.
            func timed(_ name: String, settle: Double = 0.25, page: Bool = false, _ action: () -> Void) async {
                let liveBefore = Set(model.allTabs.filter(\.isLive).map(ObjectIdentifier.init))
                let work = Work()
                let start = now()
                let first = firstCommit(since: start)
                action()
                let t1 = now()
                flush()
                let t2 = now()
                await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
                let t3 = now()
                flush()
                let ms = now() - start
                var extra: [String: Any] = ["cpu": work.mainThread, "instr": work.instructions, "split": [t1 - start, t2 - t1, t3 - t2, start + ms - t3], "first": first.ms ?? ms]
                if page, let tab = model.selectedTab, let webView = tab.webView {
                    extra["lazy"] = !liveBefore.contains(ObjectIdentifier(tab))
                    extra["pageFrame"] = await nextPresentation(webView, since: start)
                }
                record(name, ms, extra: extra)
                await settleAndMeasureStall(name, settle, work)

            }
            func press(_ name: String, _ event: NSEvent?, settle: Double = 0.25, page: Bool = false) async {
                guard let event else { result(["metric": "interact", "action": name, "preset": preset.rawValue, "missing": true]); return }
                let liveBefore = Set(model.allTabs.filter(\.isLive).map(ObjectIdentifier.init))
                let work = Work()
                let start = now()
                let first = firstCommit(since: start)
                let viaPage = dispatch(event, in: window)
                if viaPage { _ = await waitResend(timeout: 3) }
                let t1 = now()
                flush()
                let t2 = now()
                await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
                let t3 = now()
                flush()
                let ms = now() - start
                var extra: [String: Any] = ["cpu": work.mainThread, "instr": work.instructions, "split": [t1 - start, t2 - t1, t3 - t2, start + ms - t3], "viaPage": viaPage, "first": first.ms ?? ms]
                #if DEBUG
                extra["still"] = controller.webContainer.switchFrame != nil
                #endif
                if page, let tab = model.selectedTab, let webView = tab.webView {
                    extra["lazy"] = !liveBefore.contains(ObjectIdentifier(tab))
                    extra["pageFrame"] = await nextPresentation(webView, since: start)
                }
                record(name, ms, extra: extra)
                await settleAndMeasureStall(name, settle, work)

            }
            func click(_ point: NSPoint?, clicks: Int = 1) {
                guard let point else { return }
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let e = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks,
                                                  pressure: type == .leftMouseUp ? 0 : 1) {
                        window.sendEvent(e)
                    }
                }
            }
            func center(of tab: Tab) -> NSPoint? {
                window.contentView?.layoutSubtreeIfNeeded()
                if let brave = controller.chrome as? BraveChrome {
                    guard let f = brave.strip.frame(of: tab), f.width > 0 else { return nil }
                    // Left of the close button, but on the tab: many tabs make them 34–50 pt wide.
                    return brave.strip.convert(NSPoint(x: f.midX - min(20, f.width / 6), y: f.midY), to: nil)
                }
                if let arc = controller.chrome as? ArcChrome, let row = arc.sidebar.currentSpace?.row(for: tab), let superview = row.superview {
                    // The list scrolls: bring the row into view first, as the user would.
                    row.scrollToVisible(row.bounds)
                    flush()
                    return superview.convert(NSPoint(x: row.frame.midX - 20, y: row.frame.midY), to: nil)
                }
                return nil
            }
            func headerPoint(of group: TabGroup) -> NSPoint? {
                window.contentView?.layoutSubtreeIfNeeded()
                if let brave = controller.chrome as? BraveChrome {
                    guard let f = brave.strip.frame(ofHeader: group.id) else { return nil }
                    return brave.strip.convert(NSPoint(x: f.midX, y: f.midY), to: nil)
                }
                if let arc = controller.chrome as? ArcChrome, let header = arc.sidebar.currentSpace?.groupHeader(for: group), let superview = header.superview {
                    return superview.convert(NSPoint(x: header.frame.midX, y: header.frame.midY), to: nil)
                }
                return nil
            }
            func focusPage() { window.makeFirstResponder(model.selectedTab?.webView) }

            let action = only.flatMap { $0.count > 1 ? $0[1] : nil }
            var lazyClicks: [Tab] = []
            let repeats = action == nil ? rounds : action == "firsts" ? 1 : Int(ProcessInfo.processInfo.environment["KITE_BENCH_INTERACT_REPEATS"] ?? "") ?? 60
            if action != nil { Bench.mark("profileStart") }
            if action == "firsts" {   // profiling only: each overlay's first use in this process, once
                await sleep(2)   // `sample` attaches meanwhile
                focusPage()
                await press("newTab ⌘T", menuKey(#selector(BrowserWindowController.newTab(_:)), window), settle: 0.5)
                await press("escape", key("\u{1b}", code: 53, window), settle: 0.5)
                focusPage()
                await press("focusAddress ⌘L", menuKey(#selector(BrowserWindowController.openLocation(_:)), window), settle: 0.5)
                for character in "loc" { await press("type", key(String(character), code: 0, window), settle: 0.2) }
                await press("escape", key("\u{1b}", code: 53, window), settle: 0.3)
                await press("escape", key("\u{1b}", code: 53, window), settle: 0.3)
                focusPage()
                await press("find ⌘F", menuKey(#selector(BrowserWindowController.showFindBar(_:)), window), settle: 0.5)
                await press("escape (find)", key("\u{1b}", code: 53, window), settle: 0.3)
                focusPage()
                if let tab = live.first {
                    await timed("contextMenu (build)", settle: 0.3) {
                        if let arc = controller.chrome as? ArcChrome { _ = arc.contextMenu(for: tab) }
                        else { _ = BravePanels.tabContextMenu(for: tab, controller: controller) }
                    }
                }
                Bench.mark("profileEnd")
                continue
            }
            // "<a>+<b>+…": several actions in one launch. With KITE_BENCH_INTERACT_SECONDS each runs that
            // long instead, after a mark of its own and a moment for `sample` to attach.
            let actions: [String?] = action?.split(separator: "+").map(String.init) ?? [nil]
            let seconds = Double(ProcessInfo.processInfo.environment["KITE_BENCH_INTERACT_SECONDS"] ?? "")
            var turn = 0, count = 0, end = 0.0, begins = false
            let schedule = AnyIterator<String?> {
                while turn < actions.count {
                    begins = count == 0
                    if begins, let seconds { end = now() + (seconds + 1.5) * 1000 }
                    if seconds == nil ? count < repeats : now() < end { count += 1; return .some(actions[turn]) }
                    if let name = actions[turn] { Bench.mark("end:\(preset.rawValue):\(name)") }
                    (turn, count) = (turn + 1, 0)
                }
                return nil
            }
            for action in schedule {
                if begins, seconds != nil, let action {
                    Bench.mark("begin:\(preset.rawValue):\(action)")
                    await sleep(1.5)
                }
                if action == nil || action == "click" {
                    for tab in live.reversed() + live where tab !== model.selectedTab {
                        let point = center(of: tab)
                        await timed("clickTab", settle: 0.15, page: true) { click(point) }
                        if model.selectedTab !== tab { result(["metric": "interact", "action": "clickTab", "preset": preset.rawValue, "missed": true]) }
                    }
                }
                if action == nil || action == "keys" {
                    focusPage()
                    for number in [2, 5, 3, 1, 4, 1] {
                        await press("selectTab ⌘1-9", menuKey(#selector(BrowserWindowController.selectTabNumber(_:)), tag: number, window), settle: 0.15, page: true)
                    }
                    for _ in 0..<6 { await press("nextTab", menuKey(#selector(BrowserWindowController.nextTab(_:)), window), settle: 0.15, page: true) }
                    if let first = tabs.first { model.select(first) }
                }
                if action == nil || action == "lazy" {
                    // A tab that was never loaded (restored session): its page loads on selection.
                    for tab in tabs.suffix(12) where !tab.isLive && model.group(for: tab)?.isCollapsed != true {
                        let point = center(of: tab)
                        await timed("clickLazyTab", settle: 0.6, page: true) { click(point) }
                        if lazyClicks.count >= 3 { break }
                        lazyClicks.append(tab)
                    }
                    if let first = tabs.first { model.select(first) }
                }
                if action == "lazyloop" {   // profiling only: a fresh never-loaded tab each time
                    let tab = model.newTab(url: pageURL(300 + lazyClicks.count), select: false, after: tabs.first)
                    lazyClicks.append(tab)
                    await sleep(0.1)
                    let point = center(of: tab)
                    await timed("clickLazyTab", settle: 0.4, page: true) { click(point) }
                    model.close(tab)
                    await sleep(0.2)
                }
                if action == nil || action == "newtab" {
                    for _ in 0..<4 {
                        focusPage()
                        await press("newTab ⌘T", menuKey(#selector(BrowserWindowController.newTab(_:)), window), settle: 0.3)
                        if preset == .arc { await press("escape (bar)", key("\u{1b}", code: 53, window), settle: 0.3) }
                        else { await press("closeTab ⌘W (new)", menuKey(#selector(BrowserWindowController.closeTab(_:)), window), settle: 0.3) }
                    }
                    if let first = tabs.first { model.select(first) }
                }
                if action == nil || action == "close" {
                    // Close a loaded page tab (a fresh one, next to the selected tab).
                    for n in 0..<4 {
                        let tab = model.newTab(url: pageURL(100 + n), after: tabs.first)
                        _ = await waitLoad(tab.webView)
                        await sleep(0.2)
                        focusPage()
                        await press("closeTab ⌘W", menuKey(#selector(BrowserWindowController.closeTab(_:)), window), settle: 0.3, page: true)
                    }
                    if let first = tabs.first { model.select(first) }
                }
                if action == "closebusy", let busy = ProcessInfo.processInfo.environment["KITE_BENCH_BUSY_PAGE"].flatMap(URL.init(string:)) {
                    // The same with a page whose main thread is busy (a heavy web app).
                    let tab = model.newTab(url: busy, after: tabs.first)
                    _ = await waitLoad(tab.webView)
                    await sleep(0.4)
                    focusPage()
                    await press("closeTab ⌘W (busy page)", menuKey(#selector(BrowserWindowController.closeTab(_:)), window), settle: 0.3, page: true)
                    if let first = tabs.first { model.select(first) }
                }
                if action == nil || action == "type" {
                    for _ in 0..<2 {
                        focusPage()
                        await press("focusAddress ⌘L", menuKey(#selector(BrowserWindowController.openLocation(_:)), window), settle: 0.2)
                        for character in "localhost" { await press("type", key(String(character), code: 0, window), settle: 0.06) }
                        await sleep(0.3)
                        for _ in 0..<3 { await press("arrow ↓", key("\u{F701}", code: 125, window), settle: 0.1) }
                        await press("escape", key("\u{1b}", code: 53, window), settle: 0.1)
                        await press("escape", key("\u{1b}", code: 53, window), settle: 0.1)
                        focusPage()
                    }
                }
                if action == "bar" {   // a new tab's command bar (Horizontal: the address bar of a new tab)
                    focusPage()
                    await press("bar: open", menuKey(#selector(BrowserWindowController.newTab(_:)), window), settle: 0.3)
                    for character in "visited" { await press("bar: type", key(String(character), code: 0, window), settle: 0.08) }
                    for _ in 0..<2 { await press("bar: arrow ↓", key("\u{F701}", code: 125, window), settle: 0.05) }
                    for _ in 0..<2 { await press("bar: delete", key("\u{7F}", code: 51, window), settle: 0.08) }
                    await press("bar: escape", key("\u{1b}", code: 53, window), settle: 0.3)
                    if preset == .brave { controller.closeTab(nil); await sleep(0.2) }
                    if let first = tabs.first { model.select(first) }
                }
                if action == "history" {   // a word few pages have, typed on: key to history rows
                    for word in ["topic 41 ", "page 4999"] {
                        for length in 3...word.count {
                            let start = now()
                            let count = await withCheckedContinuation { continuation in
                                HistoryStore.shared.search(String(word.prefix(length)), limit: 5) { continuation.resume(returning: $0.count) }
                            }
                            result(["metric": "interact", "action": "history \(word.prefix(5)) key \(length)", "preset": preset.rawValue, "ms": now() - start, "rows": count])
                            await sleep(0.02)
                        }
                    }
                }
                if action == "scrolltabs" {   // one wheel step at a time through the whole tab list
                    if let arc = controller.chrome as? ArcChrome, let list = arc.sidebar.currentSpace?.scrollView {
                        let end = max(0, (list.documentView?.frame.height ?? 0) - list.contentSize.height)
                        for step in 0..<40 {
                            let y = end * (1 - abs(CGFloat(step) / 20 - 1))
                            await timed("scroll tabs", settle: 0.01) {
                                list.contentView.scroll(to: NSPoint(x: 0, y: y))
                                list.reflectScrolledClipView(list.contentView)
                            }
                        }
                    } else if let strip = (controller.chrome as? BraveChrome)?.strip {
                        for step in 0..<40 {
                            await timed("scroll tabs", settle: 0.01) {
                                strip.scrollTabs(by: step < 20 ? 120 : -120, at: NSPoint(x: strip.bounds.midX, y: strip.bounds.midY))
                            }
                        }
                    }
                }
                if action == "hovers" {   // the pointer crossing tab after tab
                    for tab in live.prefix(6) {
                        guard let point = center(of: tab), let moved = NSEvent.mouseEvent(
                            with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else { continue }
                        if let strip = (controller.chrome as? BraveChrome)?.strip {
                            await timed("hover tab", settle: 0.03) { strip.mouseMoved(with: moved) }
                        } else if let row = (controller.chrome as? ArcChrome)?.sidebar.currentSpace?.row(for: tab) {
                            await timed("hover tab", settle: 0.03) { row.setHovered(true) }
                            await timed("hover tab", settle: 0.03) { row.setHovered(false) }
                        }
                    }
                }
                if action == "updates", let front = tabs.first, let back = live.dropFirst().first(where: { $0 !== front }) {
                    // What pages do to the chrome while the user scrolls or types.
                    for n in 0..<4 {
                        for (name, tab) in [("front", front), ("background", back)] {
                            await timed("title (\(name))", settle: 0.02) { tab.benchTitle("A page title that changes, \(n)") }
                            await timed("progress (\(name))", settle: 0.02) { tab.notify(.progress) }
                            await timed("loading (\(name))", settle: 0.02) { tab.notify(.loading) }
                            await timed("navigation (\(name))", settle: 0.02) { tab.notify(.navigation) }
                            await timed("url (\(name))", settle: 0.02) { tab.notify(.url) }
                            await timed("favicon (\(name))", settle: 0.02) { tab.notify(.favicon) }
                        }
                        if let arc = controller.chrome as? ArcChrome {
                            let rows = (0..<ArcGlassRead.rowCount).map { ArcRGB(gray: CGFloat(($0 * 7 + n * 31) % 72) / 72) }
                            if let page = front.webView { await timed("sidebar color", settle: 0.02) { arc.pageInk.edgeRead(rows, in: page) } }
                        }
                    }
                }
                if action == "sidebardrag", let arc = controller.chrome as? ArcChrome {
                    for step in 0..<40 {
                        await timed("sidebar drag step", settle: 0.004) { arc.resizeSidebar(to: 228 + CGFloat(step < 20 ? step : 40 - step) * 6) }
                    }
                    arc.resetSidebarWidth()
                    await sleep(0.4)
                }
                if action == "drag" {   // a live window resize: a step a frame
                    let frame = window.frame
                    for step in 0..<30 {
                        let d = CGFloat(step < 15 ? step : 30 - step) * 12
                        await timed("resize step", settle: 0.004) {
                            window.setFrame(NSRect(x: frame.minX, y: frame.minY, width: frame.width + d, height: frame.height + d / 2), display: true)
                        }
                    }
                    window.setFrame(frame, display: true)
                }
                if action == nil || action == "group" {
                    for group in groups.prefix(3) {
                        let point = headerPoint(of: group)
                        await timed("collapseGroup", settle: 0.4) { click(point) }
                        let again = headerPoint(of: group)
                        await timed("expandGroup", settle: 0.4) { click(again) }
                    }
                    for group in groups where group.isCollapsed { model.setCollapsed(group, false) }
                    if let first = tabs.first { model.select(first) }
                }
                if action == nil || action == "menus" {
                    for tab in live.prefix(3) {
                        await timed("contextMenu (build)", settle: 0.05) {
                            if let arc = controller.chrome as? ArcChrome { _ = arc.contextMenu(for: tab) }
                            else { _ = BravePanels.tabContextMenu(for: tab, controller: controller) }
                        }
                    }
                    for _ in 0..<3 { await timed("appMenu (build)", settle: 0.05) { _ = AppMenu.build(controller: controller) } }
                }
                if action == nil || action == "space" {
                    for _ in 0..<2 {
                        await timed("switchSpace", settle: 0.6) { controller.switchToSpace(at: 1) }
                        await timed("switchSpace", settle: 0.6) { controller.switchToSpace(at: 0) }
                    }
                }
                if action == nil || action == "find" {
                    for _ in 0..<3 {
                        focusPage()
                        await press("find ⌘F", menuKey(#selector(BrowserWindowController.showFindBar(_:)), window), settle: 0.3)
                        await press("escape (find)", key("\u{1b}", code: 53, window), settle: 0.3)
                    }
                    focusPage()
                }
                if action == nil || action == "sidebar" {
                    for _ in 0..<4 {
                        await timed("toggleSidebar", settle: 0.5) { NSApp.sendAction(#selector(BrowserWindowController.toggleSidebar(_:)), to: controller, from: nil) }
                    }
                }
                if action == nil || action == "resize" {
                    let frame = window.frame
                    for d in [40.0, 0, -40, 0] {
                        await timed("resizeWindow", settle: 0.1) {
                            window.setFrame(NSRect(x: frame.minX, y: frame.minY, width: frame.width + d, height: frame.height), display: true)
                        }
                    }
                }
                if action == nil || action == "window" {
                    for _ in 0..<2 {
                        var opened: BrowserWindowController?
                        await timed("newWindow", settle: 0.5) { opened = app.openWindow(model: BrowserModel(isPrivate: false)) }
                        opened?.window?.close()
                        await sleep(0.3)
                    }
                }
                if action == nil || action == "hover" {
                    // The pointer moving over the tab list, one event per tab.
                    for tab in live.prefix(6) {
                        guard let point = center(of: tab), let moved = NSEvent.mouseEvent(
                            with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else { continue }
                        let view = (controller.chrome as? BraveChrome)?.strip ?? window.contentView?.hitTest(point)
                        await timed("hoverTab", settle: 0.05) { view?.mouseMoved(with: moved) }
                    }
                }
                if action == nil || action == "stalls" {
                    // How long the main thread is away from the event loop while things happen around it.
                    func stalls(_ name: String, seconds: Double, _ work: @escaping @MainActor () -> Void) async {
                        let spans = LoopSpans()
                        // In a turn of its own, so that the work itself counts.
                        await Task { @MainActor in work() }.value
                        await sleep(seconds)
                        let long = spans.stop()
                        result(["metric": "interact", "action": "longest stall: \(name)", "preset": preset.rawValue, "ms": long.max() ?? 0,
                                "spans": long.sorted(by: >).prefix(8).map { $0 }])
                    }
                    await stalls("nothing", seconds: 1) {}
                    var opened: [Tab] = []
                    await stalls("5 pages load", seconds: 2.5) {
                        for n in 0..<5 {
                            let tab = model.newTab(url: pageURL(600 + n), select: false)
                            tab.loadInBackground(size: controller.webContainer.bounds.size)
                            opened.append(tab)
                        }
                    }
                    for tab in opened { model.close(tab) }
                    await sleep(0.5)
                    await stalls("session save", seconds: 1) {
                        let provider = SessionStore.shared.windowsProvider
                        SessionStore.shared.windowsProvider = { app.windows.map(\.model.record) }
                        SessionStore.shared.saveNow(sync: false)
                        SessionStore.shared.windowsProvider = provider
                    }
                    await stalls("200 visits", seconds: 1) {
                        for n in 0..<200 {
                            if let url = URL(string: "https://stall\(n).example/") { HistoryStore.shared.recordVisit(url: url, title: "Visit \(n)") }
                        }
                    }
                }
                if action == nil || action == "session" {
                    // What a session save (3 s after any tab change) costs the main thread: the
                    // window records, with each loaded tab's back/forward list (5 pages deep).
                    for (n, tab) in live.prefix(8).enumerated() where (tab.webView?.backForwardList.backList.count ?? 0) < 4 {
                        for k in 0..<4 {
                            tab.load(pageURL(400 + n * 10 + k))
                            _ = await waitLoad(tab.webView)
                        }
                    }
                    await sleep(0.5)
                    for _ in 0..<5 {
                        let start = now()
                        _ = app.windows.map(\.model.record)   // what AppDelegate's windowsProvider builds
                        record("session records (main thread)", now() - start)
                        await sleep(0.1)
                    }
                    if let first = tabs.first { model.select(first) }
                }
                if action == nil || action == "pages" {
                    for name in ["settings", "history"] {
                        let start = now()
                        let tab = model.newTab(url: URL(string: "kite://\(name)")!)
                        let ok = await waitLoad(tab.webView)
                        flush()
                        record("open kite://\(name)", now() - start, extra: ["ok": ok])
                        await sleep(0.3)
                        model.close(tab)
                        await sleep(0.3)
                    }
                    if let first = tabs.first { model.select(first) }
                }
            }
            if action != nil { Bench.mark("profileEnd") }
        }
    }

    /// What an action cost since it began, whatever else the Mac is doing meanwhile: the main
    /// thread's CPU time (ms) and the process's instructions (millions).
    @MainActor private struct Work {
        private let startTime = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), startCount = count()
        var mainThread: Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - startTime) / 1e6 }
        var instructions: Double { Double(Self.count() - startCount) / 1e6 }

        private static func count() -> UInt64 {
            var info = rusage_info_v4()
            _ = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
            }
            return info.ri_instructions
        }
    }

    /// Every turn of the main run loop that took longer than 8 ms (a 120 Hz frame): what a key or
    /// click arriving then would wait. Time asleep doesn't count.
    @MainActor private final class LoopSpans {
        private var observer: CFRunLoopObserver?
        private var since: Double?
        private var long: [Double] = []

        init() {
            since = BenchScenario.now()
            let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.allActivities.rawValue, true, 0) { [unowned self] _, activity in
                MainActor.assumeIsolated {
                    let time = BenchScenario.now()
                    if let since, time - since > 8 { long.append(time - since) }
                    since = activity == .beforeWaiting ? nil : time
                }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            self.observer = observer
        }

        func stop() -> [Double] {
            if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
            observer = nil
            return long
        }
    }

    /// When the app commits a frame ahead of slow work (BrowserWindowController.showSelectionFirst);
    /// otherwise the first frame is the one measured at the end (`ms`).
    private final class CommitTime { var ms: Double? }
    private static func firstCommit(since start: Double) -> CommitTime {
        let box = CommitTime()
        Bench.earlyFrame = { if box.ms == nil { box.ms = now() - start } }
        return box
    }

    /// Milliseconds from `start` until WebKit commits `webView`'s next frame (nil after 2 s).
    private static func nextPresentation(_ webView: WKWebView, since start: Double) async -> Double? {
        let selector = NSSelectorFromString("_doAfterNextPresentationUpdate:")
        guard webView.responds(to: selector) else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Double?, Never>) in
            var done = false
            let block: @convention(block) () -> Void = {
                MainActor.assumeIsolated {
                    guard !done else { return }
                    done = true
                    continuation.resume(returning: now() - start)
                }
            }
            webView.perform(selector, with: block)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                MainActor.assumeIsolated {
                    guard !done else { return }
                    done = true
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// A key-down event for the main-menu item with `action` (and `tag`), using its current shortcut.
    private static func menuKey(_ action: Selector, tag: Int? = nil, _ window: NSWindow) -> NSEvent? {
        func find(_ menu: NSMenu?) -> NSMenuItem? {
            for item in menu?.items ?? [] {
                if item.action == action, tag == nil || item.tag == tag, !item.keyEquivalent.isEmpty { return item }
                if let found = find(item.submenu) { return found }
            }
            return nil
        }
        guard let item = find(NSApp.mainMenu) else { return nil }
        let codes: [String: UInt16] = ["[": 33, "]": 30, "\t": 48, "`": 50, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23,
                                       "6": 22, "7": 26, "8": 28, "9": 25, "t": 17, "w": 13, "l": 37, "k": 40, "s": 1]
        return key(item.keyEquivalent, code: codes[item.keyEquivalent.lowercased()] ?? 0, modifiers: item.keyEquivalentModifierMask, window)
    }

    private static func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], _ window: NSWindow) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
    }

    /// What AppKit does with a key-down in the key window, for a window that can't be key
    /// (bench windows never activate the app): the window's key equivalents, then the
    /// menu bar's (its action sent along the window's responder chain), then the first responder.
    /// Returns true when a web view took the event to its page first (WebKit re-sends it
    /// through NSApp.sendEvent if the page doesn't handle it; see installResendHook).
    @discardableResult
    private static func dispatch(_ event: NSEvent, in window: NSWindow) -> Bool {
        if NSApp.keyWindow === window { NSApp.sendEvent(event); return false }
        if !event.modifierFlags.intersection([.command, .control]).isEmpty {
            if window.performKeyEquivalent(with: event) { return window.firstResponder is WKWebView && !resending }
            if let item = menuItem(matching: event, in: NSApp.mainMenu), let action = item.action {
                var responder: NSResponder? = window.firstResponder ?? window
                while let current = responder, !current.responds(to: action) { responder = current.nextResponder }
                let target: AnyObject? = responder
                    ?? ((window.delegate as AnyObject?)?.responds(to: action) == true ? window.delegate : nil)
                    ?? (NSApp.delegate?.responds(to: action) == true ? NSApp.delegate : nil)
                if let target {
                    item.menu?.update()
                    NSApp.sendAction(action, to: target, from: item)
                    return false
                }
            }
        }
        window.sendEvent(event)
        return false
    }

    // WebKit hands an unhandled key event back with -[NSApplication sendEvent:], which
    // drops key-downs for a window that isn't key. Bench-only: route them like AppKit
    // would for the key window.
    private static weak var inputWindow: NSWindow?
    private static var resending = false
    private static var resendWaiter: CheckedContinuation<Bool, Never>?

    private static func installResendHook(_ window: NSWindow) {
        inputWindow = window
        let original = #selector(NSApplication.sendEvent(_:)), hook = #selector(NSApplication.kiteBenchSendEvent(_:))
        guard let a = class_getInstanceMethod(NSApplication.self, original),
              let b = class_getInstanceMethod(NSApplication.self, hook) else { return }
        method_exchangeImplementations(a, b)
    }

    /// The hook: true if it took the event.
    fileprivate static func resent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let window = inputWindow, event.windowNumber == window.windowNumber,
              NSApp.keyWindow !== window else { return false }
        resending = true
        dispatch(event, in: window)
        resending = false
        resendWaiter?.resume(returning: true)
        resendWaiter = nil
        return true
    }

    private static func waitResend(timeout: Double) async -> Bool {
        await withCheckedContinuation { continuation in
            resendWaiter = continuation
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                MainActor.assumeIsolated {
                    resendWaiter?.resume(returning: false)
                    resendWaiter = nil
                }
            }
        }
    }

    private static func menuItem(matching event: NSEvent, in menu: NSMenu?) -> NSMenuItem? {
        let relevant: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        for item in menu?.items ?? [] {
            if !item.keyEquivalent.isEmpty, item.keyEquivalent == event.charactersIgnoringModifiers,
               item.keyEquivalentModifierMask.intersection(relevant) == event.modifierFlags.intersection(relevant) {
                return item
            }
            if let found = menuItem(matching: event, in: item.submenu) { return found }
        }
        return nil
    }

    // MARK: Helpers

    static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

    static func sleep(_ seconds: Double) async { try? await Task.sleep(for: .milliseconds(Int(seconds * 1000))) }

    /// Time from `action` until its result is committed to the window server, including
    /// the work it queued for the next main-queue turn.
    private static func measure(_ window: NSWindow?, _ action: () -> Void) async -> Double {
        let start = now()
        action()
        flush()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        flush()
        return now() - start
    }

    private static func flush() {
        for window in NSApp.windows where window.isVisible { window.displayIfNeeded() }
        CATransaction.flush()
    }

    static func waitLoad(_ webView: WKWebView?, timeout: Double = 30, site: URL? = nil) async -> Bool {
        guard let webView else { return false }
        return await withCheckedContinuation { continuation in
            let key = ObjectIdentifier(webView)
            waiters[key]?.resume(returning: false)
            waiters[key] = continuation
            expectedSites[key] = site.map { BlockerBridge.site(for: $0.host ?? "") }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                MainActor.assumeIsolated { _ = waiters.removeValue(forKey: key)?.resume(returning: false) }
            }
        }
    }

    /// Navigation Timing of the page on screen (ms since navigation start).
    static func navigationTiming(_ webView: WKWebView?) async -> [String: Any] {
        guard let webView else { return [:] }
        // KITE_BENCH_WATERFALL=1: every resource with its connection phases (network diagnosis).
        let waterfall = ProcessInfo.processInfo.environment["KITE_BENCH_WATERFALL"] == "1"
        let script = """
        (() => { const n = performance.getEntriesByType('navigation')[0];
          const f = performance.getEntriesByName('first-contentful-paint')[0];
          const r = performance.getEntriesByType('resource').sort((a, b) => b.responseEnd - a.responseEnd).slice(0, 3)
            .map(e => [e.name.slice(0, 90), Math.round(e.startTime), Math.round(e.responseEnd), e.initiatorType]);
          const phases = e => [Math.round(e.startTime), Math.round(e.domainLookupStart), Math.round(e.domainLookupEnd),
            Math.round(e.connectStart), Math.round(e.secureConnectionStart), Math.round(e.connectEnd),
            Math.round(e.requestStart), Math.round(e.responseStart), Math.round(e.responseEnd), e.nextHopProtocol,
            e.transferSize, e.initiatorType, e.name.slice(0, 160)];
          const w = \(waterfall) ? performance.getEntriesByType('resource').map(phases) : undefined;
          return JSON.stringify({ ttfb: n ? n.responseStart : -1, dcl: n ? n.domContentLoadedEventEnd : -1,
            load: n ? n.loadEventEnd : -1, fcp: f ? f.startTime : -1,
            redirect: n ? n.redirectEnd - n.redirectStart : -1, main: n ? phases(n) : undefined,
            resources: performance.getEntriesByType('resource').length, last: r, waterfall: w,
            bytes: performance.getEntriesByType('resource').concat(n ? [n] : []).reduce((s, e) => s + (e.transferSize || 0), 0),
            cached: performance.getEntriesByType('resource').filter(e => e.transferSize === 0 && e.decodedBodySize > 0).length }); })()
        """
        return await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(script) { value, _ in
                let data = (value as? String).map { Data($0.utf8) } ?? Data()
                continuation.resume(returning: ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:])
            }
        }
    }

    static func result(_ fields: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return }
        Bench.writeLine("result\t" + String(decoding: data, as: UTF8.self))
    }
}

extension NSApplication {
    /// Exchanged with sendEvent(_:) by BenchScenario's input scenario only.
    @objc fileprivate func kiteBenchSendEvent(_ event: NSEvent) {
        if MainActor.assumeIsolated({ BenchScenario.resent(event) }) { return }
        kiteBenchSendEvent(event)   // the original implementation
    }
}
#else
/// The shipping build has no scenarios (see above); launch marks still work.
@MainActor
enum BenchScenario {
    static func navigationEnded(_ webView: WKWebView, error: Error?) {}
    static func didRender(_ webView: WKWebView) {}
    static func start(_ app: AppDelegate, _ controller: BrowserWindowController) {
        guard Bench.enabled, let name = ProcessInfo.processInfo.environment["KITE_BENCH_SCENARIO"] else { return }
        Bench.writeLine("error\tscenario \(name) needs a bench build (KITE_BUILD_FLAGS=\"-Xswiftc -DKITE_BENCH\")")
        FileHandle.standardError.write(Data("Kite: KITE_BENCH_SCENARIO needs a build with -Xswiftc -DKITE_BENCH\n".utf8))
    }
}
#endif
