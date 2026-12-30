#if DEBUG || KITE_BENCH
import UIKit
import WebKit

/// In-app benchmark scenarios (KITE_BENCH_SCENARIO), started once the first window is on
/// screen. Pages come from the test runner's local server (KITE_BENCH_BASE, e.g.
/// `http://127.0.0.1:8123`); `127.0.0.1` and `localhost` are two sites of it (other
/// `*.localhost` names take seconds to resolve in the simulator).
/// Results are `result\t<json>` lines in the bench log, `done` ends the run.
@MainActor
enum BenchScenario {
    static func install() {
        guard let name = Bench.environment["KITE_BENCH_SCENARIO"], !name.isEmpty else { return }
        WebHooks.shared.firstPaint.append { tab in waiters.fire(.paint, tab) }
        WebHooks.shared.didFinish.append { tab in waiters.fire(.finish, tab) }
        Task { @MainActor in
            // The first window, after its first frame.
            var browser: BrowserViewController?
            for _ in 0..<200 {
                browser = BrowserViewController.all.first { $0.viewIfLoaded?.window != nil }
                if browser != nil { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard let browser else { Bench.write("error\tno window"); Bench.write("done"); return }
            try? await Task.sleep(nanoseconds: 1_500_000_000)   // launch work settles (blocker lists)
            await WebEngine.shared.blocker.whenReady()
            switch name {
            case "loads": await loads(browser)
            case "memory": await memory(browser)
            case "idle": await idle(browser)
            case "scroll": await scroll(browser)
            default: Bench.write("error\tunknown scenario \(name)")
            }
            Bench.write("done")
        }
    }

    // MARK: Waiting for page milestones

    enum Event { case paint, finish }

    @MainActor
    final class Waiters {
        private var handlers: [UUID: (Tab, @MainActor (Event) -> Void)] = [:]
        func fire(_ event: Event, _ tab: Tab) {
            for (_, handler) in handlers where handler.0 === tab { handler.1(event) }
        }
        func add(_ tab: Tab, _ body: @escaping @MainActor (Event) -> Void) -> UUID {
            let id = UUID()
            handlers[id] = (tab, body)
            return id
        }
        func remove(_ id: UUID) { handlers[id] = nil }
    }

    static let waiters = Waiters()

    /// The two sites of the page server, alternating.
    static func site(_ index: Int) -> String { index % 2 == 0 ? "127.0.0.1" : "localhost" }

    static var base: String { Bench.environment["KITE_BENCH_BASE"] ?? "http://127.0.0.1:8123" }
    static func page(_ host: String? = nil, _ path: String) -> URL {
        var components = URLComponents(string: base)!
        if let host { components.host = host }
        components.path = path
        return components.url!
    }

    static func now() -> Double { CACurrentMediaTime() * 1000 }

    /// Runs `action`, then waits for the tab's first visually non-empty layout and its
    /// `didFinish` (at most `timeout` s; a page restored from the back/forward cache may
    /// report no paint: then 0.5 s after `didFinish`). Returns ms from the action to each
    /// (-1: didn't happen).
    static func timed(_ tab: @escaping () -> Tab?, timeout: Double = 10, _ action: () -> Void) async -> (paint: Double, finish: Double) {
        let start = now()
        action()
        guard let target = tab() else { return (-1, -1) }
        return await withCheckedContinuation { continuation in
            MainActor.assumeIsolated {
                var paint = -1.0, finish = -1.0, done = false
                var token: UUID?
                @MainActor func complete() {
                    guard !done else { return }
                    done = true
                    if let token { waiters.remove(token) }
                    continuation.resume(returning: (paint, finish))
                }
                token = waiters.add(target) { event in
                    if event == .paint, paint < 0 { paint = now() - start }
                    if event == .finish, finish < 0 {
                        finish = now() - start
                        if paint < 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { complete() } } }
                    }
                    if paint >= 0, finish >= 0 { complete() }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { MainActor.assumeIsolated { complete() } }
            }
        }
    }

    static func settle(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    // MARK: loads

    /// Typed address in a new tab (with and without the spare web view), typed address to
    /// another site in the same tab, a same-site link, back, reload. 5 rounds.
    static func loads(_ browser: BrowserViewController) async {
        let store = browser.store
        let rounds = Int(Bench.environment["KITE_BENCH_ROUNDS"] ?? "") ?? 5
        var site = 0
        func nextSite() -> String { site += 1; return BenchScenario.site(site) }
        for round in 0..<rounds {
            // New tab, typed address, no spare.
            WebEngine.shared.dropSpareWebView()
            store.open(nil)
            await settle(0.5)
            var r = await timed({ store.selected }) { browser.navigate(page(nextSite(), "/article").absoluteString) }
            Bench.result(["scenario": "loads", "action": "newTabTyped", "round": round, "paint": r.paint, "finish": r.finish])
            await settle(0.5)

            // New tab, the user focused the address field a second before (spare web view).
            store.open(nil)
            WebEngine.shared.prepareSpareWebView(isPrivate: false)
            await settle(1.0)
            r = await timed({ store.selected }) { browser.navigate(page(nextSite(), "/article").absoluteString) }
            Bench.result(["scenario": "loads", "action": "newTabTypedSpare", "round": round, "paint": r.paint, "finish": r.finish])
            await settle(0.5)

            // Same tab: another site, then a page of the same site, back, reload.
            r = await timed({ store.selected }) { browser.navigate(page(nextSite(), "/article").absoluteString) }
            Bench.result(["scenario": "loads", "action": "typedOtherSite", "round": round, "paint": r.paint, "finish": r.finish])
            await settle(0.5)
            let host = store.selected?.url?.host
            r = await timed({ store.selected }) { store.selected?.load(page(host, "/app")) }
            Bench.result(["scenario": "loads", "action": "sameSite", "round": round, "paint": r.paint, "finish": r.finish])
            await settle(0.5)
            r = await timed({ store.selected }) { store.selected?.goBack() }
            Bench.result(["scenario": "loads", "action": "back", "round": round, "paint": r.paint, "finish": r.finish])
            await settle(0.5)
            r = await timed({ store.selected }) { store.selected?.reload() }
            Bench.result(["scenario": "loads", "action": "reload", "round": round, "paint": r.paint, "finish": r.finish])
            await settle(0.5)

            // A tab without a web view (restored / slept) selected again.
            if let tab = store.selected {
                let other = store.open(page(nextSite(), "/article"), select: true)
                _ = await timed({ other }) {}
                await settle(0.5)
                tab.sleep()
                r = await timed({ tab }) { store.select(tab) }
                Bench.result(["scenario": "loads", "action": "selectSlept", "round": round, "paint": r.paint, "finish": r.finish])
            }
            await settle(0.5)
            for tab in store.visibleTabs.dropFirst() { store.close(tab) }
        }
    }

    // MARK: memory

    static func sample(_ browser: BrowserViewController, _ phase: String) {
        var web: UInt64 = 0, count = 0, pids = Set<pid_t>()
        for tab in browser.store.allTabs {
            guard let webView = tab.webView else { continue }
            let pid = ProcessStats.webProcessID(webView)
            if pid > 0, pids.insert(pid).inserted, let usage = ProcessStats.usage(of: pid) { web += usage.footprint; count += 1 }
        }
        if let spare = WebEngine.shared.spareForBench {
            let pid = ProcessStats.webProcessID(spare)
            if pid > 0, pids.insert(pid).inserted, let usage = ProcessStats.usage(of: pid) { web += usage.footprint; count += 1 }
        }
        var fields: [String: Any] = ["scenario": "memory", "phase": phase,
                                     "app": Double(ProcessStats.appFootprint) / 1_048_576,
                                     "web": Double(web) / 1_048_576, "webProcesses": count,
                                     "liveTabs": browser.store.allTabs.filter(\.hasWebView).count,
                                     "tabs": browser.store.allTabs.count]
        for (name, pid) in ProcessStats.helperProcessIDs(browser.store.selected?.webView) {
            if let usage = ProcessStats.usage(of: pid) { fields[name] = Double(usage.footprint) / 1_048_576 }
        }
        Bench.result(fields)
    }

    /// N tabs of local pages, each shown and loaded in turn (so each leaves a tab overview
    /// snapshot), then: after load, after a memory warning, after sleeping hidden tabs.
    static func memory(_ browser: BrowserViewController) async {
        let store = browser.store
        let count = Int(Bench.environment["KITE_BENCH_TABS"] ?? "") ?? 5
        sample(browser, "start")
        for index in 0..<count {
            let url = page(site(index), index % 2 == 0 ? "/article" : "/heavy")
            let tab: Tab
            if index == 0, let first = store.selected, first.isBlank { tab = first; _ = await timed({ tab }) { browser.navigate(url.absoluteString) } }
            else { tab = store.open(url); _ = await timed({ tab }) {} }
            await settle(0.3)
        }
        // Back through every tab once (tab overview snapshots of each).
        for tab in store.visibleTabs { store.select(tab); await settle(0.4) }
        await settle(5)
        sample(browser, "loaded")
        TabLifecycle.shared.handleMemoryWarning()
        await settle(5)
        sample(browser, "warning")
        TabLifecycle.shared.handleMemoryWarning()
        await settle(5)
        sample(browser, "secondWarning")
        for tab in store.allTabs where tab !== store.selected { tab.sleep() }
        await settle(4)
        sample(browser, "slept")
    }

    // MARK: idle

    static func cpu(_ browser: BrowserViewController, _ seconds: Double, _ phase: String) async {
        func read() -> [String: ProcessStats.Usage] {
            var all: [String: ProcessStats.Usage] = [:]
            all["app"] = ProcessStats.usage(of: getpid())
            for tab in browser.store.allTabs {
                if let webView = tab.webView, case let pid = ProcessStats.webProcessID(webView), pid > 0 {
                    all["web\(pid)"] = ProcessStats.usage(of: pid)
                }
            }
            for (name, pid) in ProcessStats.helperProcessIDs(browser.store.selected?.webView) { all[name] = ProcessStats.usage(of: pid) }
            return all
        }
        let before = read()
        await settle(seconds)
        let after = read()
        var fields: [String: Any] = ["scenario": "idle", "phase": phase, "seconds": seconds]
        var webCPU = 0.0, webWakeups = 0.0
        for (name, end) in after {
            guard let start = before[name] else { continue }
            let cpu = Double(end.cpu &- start.cpu) / 1e6, wakeups = Double(end.wakeups &- start.wakeups)
            if name.hasPrefix("web") { webCPU += cpu; webWakeups += wakeups }
            else { fields[name + "CPU"] = cpu; fields[name + "Wakeups"] = wakeups }
        }
        fields["webCPU"] = webCPU
        fields["webWakeups"] = webWakeups
        fields["lifecycleTimer"] = TabLifecycle.shared.hasTimerForBench
        Bench.result(fields)
    }

    /// CPU and wakeups at rest: a loaded page on screen (plus two background tabs), then the
    /// start page.
    static func idle(_ browser: BrowserViewController) async {
        let store = browser.store
        let seconds = Double(Bench.environment["KITE_BENCH_IDLE_SECONDS"] ?? "") ?? 10
        for index in 0..<2 {
            let tab = store.open(page(site(index), "/article"))
            _ = await timed({ tab }) {}
        }
        let front = store.open(page(site(0), "/article?front"))
        _ = await timed({ front }) {}
        await settle(5)
        await cpu(browser, seconds, "page")
        store.open(nil)
        await settle(5)
        await cpu(browser, seconds, "startPage")
    }

    // MARK: scroll

    /// Frame intervals while something moves: a frame is a hitch when it came more than half
    /// a frame late (Apple's definition); `hitchMs` is the time lost, per second of motion.
    final class FrameMeter: NSObject {
        private var link: CADisplayLink?
        private var last: CFTimeInterval = 0
        private(set) var frames = 0, hitches = 0
        private(set) var hitchTime: Double = 0, longest: Double = 0, elapsed: Double = 0
        var onFrame: ((CADisplayLink) -> Void)?

        func start() {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            // The display's full rate (120 Hz on ProMotion devices; a link without a range
            // may tick at 60 there and miss half the frames it should judge).
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        @objc private func tick(_ link: CADisplayLink) {
            if last > 0 {
                let interval = link.timestamp - last, expected = link.duration
                frames += 1; elapsed += interval
                if expected > 0, interval > expected * 1.5 { hitches += 1; hitchTime += (interval - expected) * 1000 }
                longest = max(longest, interval * 1000)
            }
            last = link.timestamp
            onFrame?(link)
        }

        func stop() { link?.invalidate(); link = nil }

        func report(_ phase: String) {
            Bench.result(["scenario": "scroll", "phase": phase, "frames": frames, "hitches": hitches,
                          "hitchMsPerS": elapsed > 0 ? hitchTime / elapsed : 0, "longestMs": longest,
                          "seconds": elapsed])
        }
    }

    /// Scrolls `scrollView` down and back up by `points` per 60 Hz frame, measuring every frame.
    static func scrollMeasured(_ scrollView: UIScrollView, _ phase: String, points: CGFloat = 24) async {
        let meter = FrameMeter()
        let bottom = max(0, scrollView.contentSize.height + scrollView.adjustedContentInset.bottom - scrollView.bounds.height)
        let top = -scrollView.adjustedContentInset.top
        var direction: CGFloat = 1, passes = 0
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            meter.onFrame = { link in
                // `points` per 60 Hz frame: the same speed at 120 Hz.
                let step = points * CGFloat(max(link.targetTimestamp - link.timestamp, 1.0 / 120) * 60)
                var y = scrollView.contentOffset.y + direction * step
                if y >= bottom { y = bottom; direction = -1; passes += 1 }
                if y <= top, direction < 0 { y = top; direction = 1; passes += 1 }
                scrollView.contentOffset.y = y
                if passes >= 2 || meter.elapsed > 8 { meter.stop(); done.resume() }
            }
            meter.start()
        }
        meter.report(phase)
    }

    /// Open the tab overview (animated) and scroll it, then a long page; tabs from
    /// KITE_BENCH_SESSION (records: no web view but the selected one's).
    static func scroll(_ browser: BrowserViewController) async {
        let store = browser.store
        if let tab = store.selected, tab.isBlank || tab.webView == nil {
            _ = await timed({ store.selected }) { browser.navigate(page(site(0), "/article").absoluteString) }
        }
        await settle(2)
        if let scrollView = store.selected?.webView?.scrollView { await scrollMeasured(scrollView, "page") }
        await settle(1)
        for round in 0..<3 {
            let meter = FrameMeter(); meter.start()
            browser.chrome?.showTabOverview()
            await settle(0.8)
            meter.stop(); meter.report("overviewOpen\(round)")
            if round == 0, let grid = browser.presentedViewController?.view.firstSubview(of: UICollectionView.self) {
                await settle(0.5)
                await scrollMeasured(grid, "overviewScroll", points: 30)
            }
            let close = FrameMeter(); close.start()
            browser.presentedViewController?.dismiss(animated: true)
            await settle(0.8)
            close.stop(); close.report("overviewClose\(round)")
            await settle(0.5)
        }
    }
}

private extension UIView {
    func firstSubview<T: UIView>(of type: T.Type) -> T? {
        for view in subviews {
            if let match = view as? T { return match }
            if let match = view.firstSubview(of: type) { return match }
        }
        return nil
    }
}
#endif
