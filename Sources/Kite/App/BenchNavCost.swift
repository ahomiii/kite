import AppKit
import WebKit
import BlockerKit

#if DEBUG || KITE_BENCH
/// `KITE_BENCH_SCENARIO=navcost`: what each part of the ad blocker adds to a page load. Loads the
/// same local page (KITE_BENCH_PAGE) over and over in one tab and switches parts of the blocker
/// off between the loads of one run (`KITE_BENCH_VARIANTS`, `name=part+part` separated by
/// spaces; `off` takes the blocker out of the tab), so every variant sees the same machine load.
/// Per load: time to the first layout with content and to `load`, the page's own timeline, the
/// time inside `prepareMainFrame`, and the instructions the app, the page's process and the
/// network process retired (which other work on the machine hardly changes).
@MainActor
enum BenchNavCost {
    /// Milliseconds of each `prepareMainFrame` since the load began.
    static var prepares: [Double] = []

    private struct Usage { var instructions: UInt64 = 0, cycles: UInt64 = 0, faults: UInt64 = 0 }

    private static func usage(_ pid: pid_t) -> Usage {
        guard pid > 0 else { return Usage() }
        var info = rusage_info_v6()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
        }
        return status == 0 ? Usage(instructions: info.ri_instructions, cycles: info.ri_cycles) : Usage()
    }

    private static func process(_ object: NSObject?, _ key: String) -> pid_t {
        guard let object, object.responds(to: NSSelectorFromString(key)) else { return 0 }
        return (object.value(forKey: key) as? NSNumber)?.int32Value ?? 0
    }

    static func run(_ controller: BrowserWindowController) async {
        let environment = ProcessInfo.processInfo.environment
        guard let page = environment["KITE_BENCH_PAGE"].flatMap(URLComponents.init(string:)), let tab = controller.model.selectedTab else { return }
        let rounds = Int(environment["KITE_BENCH_ROUNDS"] ?? "") ?? 10
        let actions = (environment["KITE_BENCH_ACTIONS"] ?? "new site|same site|other site|link click|reload").split(separator: "|").map(String.init)
        let variants = (environment["KITE_BENCH_VARIANTS"] ?? "full= off=").split(separator: " ").map { text -> (String, Set<String>) in
            let parts = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (String(parts[0]), Set((parts.count > 1 ? parts[1] : "").split(separator: "+").map(String.init)))
        }
        var serial = 0
        func freshURL(_ host: String) -> URL {
            serial += 1
            var components = page
            components.host = host
            components.path += "-\(serial)"
            return components.url!
        }
        func measure(_ variant: String, _ action: String, _ body: () -> Void) async {
            let network: pid_t = [process(tab.webView?.configuration.websiteDataStore, "_networkProcessIdentifier"),
                           process(tab.webView?.configuration.value(forKey: "processPool") as? NSObject, "_networkProcessIdentifier")].first { $0 > 0 } ?? 0
            let contentBefore = process(tab.webView, "_webProcessIdentifier")
            let before = (usage(getpid()), usage(contentBefore), usage(network))
            prepares = []
            let start = BenchScenario.now()
            body()
            let ok = await BenchScenario.waitLoad(tab.webView, timeout: 20)
            let elapsed = BenchScenario.now() - start
            await BenchScenario.sleep(0.25)
            let content = process(tab.webView, "_webProcessIdentifier")
            let after = (usage(getpid()), usage(content), usage(network))
            let base = content == contentBefore ? before.1 : Usage()
            func million(_ a: UInt64, _ b: UInt64) -> Double { a >= b ? Double(a - b) / 1e6 : -1 }
            let timing = await BenchScenario.navigationTiming(tab.webView)
            BenchScenario.result(["metric": "nav", "variant": variant, "action": action, "ok": ok, "ms": elapsed,
                                  "render": BenchScenario.renderTime(tab.webView, since: start) ?? -1, "nav": timing, "prepares": prepares,
                                  "newProcess": content != contentBefore,
                                  "ui": million(after.0.instructions, before.0.instructions), "web": million(after.1.instructions, base.instructions),
                                  "net": million(after.2.instructions, before.2.instructions),
                                  "uiCycles": million(after.0.cycles, before.0.cycles), "webCycles": million(after.1.cycles, base.cycles),
                                  "netCycles": million(after.2.cycles, before.2.cycles)])
            await BenchScenario.sleep(0.1)
        }
        for round in 0..<rounds {
            for index in variants.indices {
                let (name, off) = variants[(index + round) % variants.count]
                ResearchSwitches.off = off
                guard let view = tab.webView else { return }
                WebEngine.shared.blocker.detach(from: view.configuration.userContentController)
                if name != "off" { WebEngine.shared.blocker.attach(to: view.configuration.userContentController) }
                controller.open(freshURL("127.0.0.1"))   // not counted: the processes take in the change
                _ = await BenchScenario.waitLoad(view)
                await BenchScenario.sleep(0.3)
                for action in actions {
                    let host = tab.webView?.url?.host ?? "127.0.0.1"
                    switch action {
                    case "new site":
                        await BenchScenario.sleep(1.2)
                        await measure(name, action) { controller.open(freshURL("n\(serial + 1).localhost")) }
                    case "same site": await measure(name, action) { controller.open(freshURL(host)) }
                    case "other site": await measure(name, action) { controller.open(freshURL(host == "127.0.0.1" ? "localhost" : "127.0.0.1")) }
                    case "link click": await measure(name, action) { if let view = tab.webView { BenchScenario.clickNextLink(view) } }
                    case "reload": await measure(name, action) { tab.webView?.reload() }
                    default: break
                    }
                }
            }
        }
        ResearchSwitches.off = []
    }
}
#endif
