import AppKit
import WebKit

#if DEBUG || KITE_BENCH
/// `KITE_BENCH_SKIP_STEPS=rest,tick` leaves steps out: side A of an A/B of what they do.
/// `KITE_BENCH_SCENARIO=lifecycle`: who owns each WebKit process and what it holds, over time
/// (scripts/bench-lifecycle.sh). `KITE_BENCH_STEPS` is a `;`-separated script run in the bench window:
///
///   open:<url>      a new tab in front (the first one reuses the window's empty tab), waits for its load
///   load:<url>      the selected tab goes there, waits for the load
///   wait:<s>        sleep
///   mark:<name>     a milestone in the bench log
///   idle:<s>        every hidden tab was left <s> seconds ago
///   slept:<label>   like `tour` for sleeping tabs: until the reloaded page has content (`wake` results)
///   until:<s>       sleep until <s> seconds after the scenario began
///   snap:<label>    one `process` result per WebKit process: role, footprint, WebKit's state
///   select:<i>      tab <i> of the strip, timed like the `switch` scenario (`switchBack` results)
///   tour:<label>    every tab but the selected one, timed, each shown for 1.5 s, then the first again
///   close:<i>       closes tab <i>; a `closed` result says when its web content process exited
///   sleep:<i>       puts tab <i> to sleep; the same result
///   release         what a pressure warning does to hidden tabs (TabLifecycle.releaseHiddenTabMemory)
///   compact         Tier-1 compaction of every hidden tab now
///   tick            one TabLifecycle timer tick
///   engine:<level>  a memory pressure notification (moderate, critical) in Chromium's browser process
///   trim            every back/forward cache goes
///   gc              a JavaScript garbage collection in every web content process
///   spare           prepares the spare web view
///   agent:<url>     an agent opens a page in its off-screen window (the new_tab tool)
///   other:<url>     the same by a second agent, in a window of its own
///   left:<s>        every agent page but the last one opened: no agent used it for <s> seconds
///   preload:<url>   the selected page's link <url> is hovered: its page loads hidden (--predict)
///   click:<url>     …and clicked: the tab takes that page over
///   throttle:<n>    every hidden page's process: WebKit's throttle state (0 suspended)
///   rest            the minute check of AgentHub while other agents are at work
@MainActor
enum BenchLifecycle {
    private static var began = 0.0
    private static let tools = AgentTools()
    private static var agentPages: [Tab] = []

    static func run(_ controller: BrowserWindowController) async {
        began = BenchScenario.now()
        let steps = (ProcessInfo.processInfo.environment["KITE_BENCH_STEPS"] ?? "").split(separator: ";").map(String.init)
        let skipped = Set((ProcessInfo.processInfo.environment["KITE_BENCH_SKIP_STEPS"] ?? "").split(separator: ",").map(String.init))
        for step in steps {
            let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
            if skipped.contains(parts.first ?? "") { continue }
            let value = parts.count > 1 ? parts[1] : ""
            await perform(parts.first ?? "", value, controller)
        }
    }

    private static func perform(_ name: String, _ value: String, _ controller: BrowserWindowController) async {
        let model = controller.model
        let tabs = model.stripTabs
        let tab = Int(value).flatMap { tabs.indices.contains($0) ? tabs[$0] : nil }
        switch name {
        case "open", "load":
            guard let url = URL(string: value) else { return }
            let target: Tab
            if let selected = model.selectedTab, name == "load" || selected.webView == nil || tabs.count == 1 && selected.url?.absoluteString == "about:blank" {
                target = selected
                target.load(url)
                controller.showSelectedTab()
            } else {
                target = model.newTab(url: url)
            }
            for _ in 0..<50 where target.webView == nil { await BenchScenario.sleep(0.02) }
            let ok = await BenchScenario.waitLoad(target.webView, timeout: 12)
            BenchScenario.result(["metric": "opened", "url": value, "ok": ok])
        case "mark": Bench.mark(value)   // a driver outside samples the processes at these
        case "idle": for tab in model.allTabs where tab !== model.selectedTab { tab.lastActive = Date().addingTimeInterval(-(Double(value) ?? 0)) }
        case "slept":
            guard let front = model.selectedTab else { return }
            for tab in tabs where tab !== front {
                await BenchScenario.wake(tab, label: value, controller)
                await BenchScenario.sleep(1)
            }
            model.select(front)
        case "wait": await BenchScenario.sleep(Double(value) ?? 0)
        case "until": await BenchScenario.sleep(max(0, (Double(value) ?? 0) - (BenchScenario.now() - began) / 1000))
        case "snap": snapshot(value, controller)
        case "select": if let tab { await BenchScenario.switchBack(to: tab, label: "select", controller) }
        case "tour":
            guard let front = model.selectedTab else { return }
            for tab in tabs where tab !== front {
                await BenchScenario.switchBack(to: tab, label: value, controller)
                await BenchScenario.sleep(1.5)
            }
            model.select(front)
        case "close", "sleep":
            guard let tab, let view = tab.webView, let pid = TaskManager.webProcessID(view) else { return }
            let host = tab.url?.host ?? ""
            if name == "close" { model.close(tab) } else { tab.discard() }
            let start = BenchScenario.now()
            while kill(pid, 0) == 0, BenchScenario.now() - start < 60_000 { await BenchScenario.sleep(0.02) }
            BenchScenario.result(["metric": "closed", "how": name, "host": host, "exitMs": kill(pid, 0) == 0 ? -1 : BenchScenario.now() - start])
        case "release": TabLifecycle.shared.releaseHiddenTabMemory(hiddenFor: 0)
        case "compact": TabLifecycle.shared.compactIdleTabs(olderThan: 0)
        case "tick": TabLifecycle.shared.tick()
        case "engine":   // Chromium's browser process gives memory back (DevTools; no page is touched)
            guard let view = model.selectedTab?.webView as? ChromiumWebView else { return }
            _ = try? await view.devTools("Memory.simulatePressureNotification", ["level": value])
        case "trim": TabLifecycle.shared.trimBackForwardCaches(all: true)
        case "gc": WebEngine.shared.sharedProcessPool.perform(NSSelectorFromString("_garbageCollectJavaScriptObjectsForTesting"))
        case "spare": WebEngine.shared.prepareSpareWebView(for: model)
        case "agent", "other":
            let client = name == "agent" ? "Bench" : "Other agent"
            _ = await tools.call("new_tab", ["url": value], client: client)
            if let tab = AgentWorkspace.shared.currentTab(for: client) { agentPages.append(tab) }
        case "left":
            let age = Double(value) ?? 0
            for tab in agentPages.dropLast() {
                tab.lastActive = Date().addingTimeInterval(-age)
                if let view = tab.webView { AgentHooks.setUsedForTesting(view, secondsAgo: age) }
            }
        case "preload", "click":
            guard let url = URL(string: value), let tab = model.selectedTab, let view = tab.webView else { return }
            if name == "preload" { Preloader.shared.linkCandidate(url, kind: .hover, in: view, of: tab); return }
            BenchScenario.result(["metric": "click", "adopted": tab.adoptPreloadedLink(url)])
            controller.showSelectedTab()
        case "throttle":
            let selector = NSSelectorFromString("_setThrottleStateForTesting:")
            for tab in tabs where tab !== model.selectedTab {
                guard let view = tab.webView, let method = class_getInstanceMethod(WKWebView.self, selector) else { continue }
                typealias Setter = @convention(c) (AnyObject, Selector, Int32) -> Void
                unsafeBitCast(method_getImplementation(method), to: Setter.self)(view, selector, Int32(value) ?? 0)
            }
        case "rest": tools.restUnusedPages()
        default: break
        }
    }

    /// Every WebKit process of this app: what it is for, its footprint and WebKit's idea of its state.
    private static func snapshot(_ label: String, _ controller: BrowserWindowController) {
        let pool = WebEngine.shared.sharedProcessPool
        let at = (BenchScenario.now() - began) / 1000
        var roles: [pid_t: [String]] = [:]
        func add(_ view: WKWebView?, _ role: String) {
            guard let view, let pid = TaskManager.webProcessID(view) else { return }
            roles[pid, default: []].append(role)
        }
        var named: Set<ObjectIdentifier> = []
        func name(_ view: WKWebView?, _ role: String) {
            guard let view else { return }
            named.insert(ObjectIdentifier(view))
            add(view, role)
        }
        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] {
            for tab in controller.model.allTabs {
                let state = tab === controller.model.selectedTab ? "front" : tab.isCompacted ? "compacted" : tab.memoryReleased ? "released" : "hidden"
                name(tab.webView, "\(state) \(tab.url?.host ?? "-")")
            }
        }
        for tab in controller.model.allTabs {
            guard let view = tab.webView else { continue }
            BenchScenario.result(["metric": "page", "label": label, "at": at, "host": tab.url?.host ?? "", "title": view.title ?? "",
                                  "loading": view.isLoading, "progress": view.estimatedProgress])
        }
        name(WebEngine.shared.spareWebViewForHints(isPrivate: false), "spare")
        for page in Preloader.instance?.pages ?? [] { name(page.host.webView, "preload \(page.url.host ?? "-")") }
        for pid in (pool.value(forKey: "_prewarmedProcessIdentifiersForTesting") as? [NSNumber]) ?? [] {
            roles[pid.int32Value, default: []].append("prewarmed")
        }
        let selector = NSSelectorFromString("_webContentProcessInfo")
        let infos = WKProcessPool.responds(to: selector)
            ? (WKProcessPool.perform(selector)?.takeUnretainedValue() as? [NSObject]) ?? [] : []
        for info in infos {
            guard let pid = (info.value(forKey: "pid") as? NSNumber)?.int32Value else { continue }
            for case let view as WKWebView in (info.value(forKey: "webViews") as? [Any]) ?? [] where !named.contains(ObjectIdentifier(view)) {
                roles[pid, default: []].append("other web view \(view.url?.host ?? "-")")
            }
            if info.value(forKey: "runningServiceWorkers") as? Bool == true { roles[pid, default: []].append("service worker") }
            if info.value(forKey: "runningSharedWorkers") as? Bool == true { roles[pid, default: []].append("shared worker") }
            BenchScenario.result([
                "metric": "process", "label": label, "at": at, "pid": Int(pid), "kind": "content",
                "role": (roles[pid] ?? ["no page"]).joined(separator: " + "),
                "mb": megabytes(pid), "cpu": cpu(pid), "state": (info.value(forKey: "state") as? NSNumber)?.intValue ?? -1,   // 0 foreground, 1 background, 2 suspended
                "suspendedS": (info.value(forKey: "totalSuspendedTime") as? NSNumber)?.doubleValue ?? -1,
            ])
        }
        for (kind, key) in [("gpu", "_gpuProcessIdentifier"), ("network", "_networkProcessIdentifier")] {
            let pid = (kind == "gpu" ? pool.value(forKey: key) : controller.model.selectedTab?.webView?.value(forKey: key)) as? NSNumber
            guard let pid = pid?.int32Value, pid > 0 else { continue }
            BenchScenario.result(["metric": "process", "label": label, "at": at, "pid": Int(pid), "kind": kind, "role": kind, "mb": megabytes(pid), "cpu": cpu(pid)])
        }
        BenchScenario.result(["metric": "process", "label": label, "at": at, "pid": Int(getpid()), "kind": "ui", "role": "ui", "mb": megabytes(getpid()), "cpu": cpu(getpid())])
    }

    private static func cpu(_ pid: pid_t) -> Double { Double(TaskManager.usage(of: pid)?.cpu ?? 0) / 1e6 }

    private static func megabytes(_ pid: pid_t) -> Double {
        Double(TaskManager.usage(of: pid)?.footprint ?? 0) / 1_048_576
    }
}
#endif
