// What Kite's page scripts add to a web content process, measured outside Kite
// (scripts/bench-frames.sh): the scripts a Kite tab really has (dumped by a bench build,
// KITE_BENCH_DUMP_SCRIPTS) go into a bare WKWebView in different combinations, interleaved,
// and the kernel's counters of its web content process are read: instructions (nearly
// noise-free, unlike time), CPU time, footprint, wakeups at rest.
//
//   frameprobe <variants.json> <page url> <reps> [idle seconds]
//
// variants.json: [{"name", "scripts": [{"source", "time": 0|1, "main": bool, "world": "page"|name}],
//                  "styles": [css], "handlers": [{"name", "world", "reply": null|string}]}]
// One JSON line per run. It has no window at all (and no Dock icon, no menu bar, no sound), so nothing
// can reach the screen. The page is therefore a hidden one: no rendering updates, no animation frames.
import AppKit
import WebKit

struct Script: Decodable { var source: String, time: Int, main: Bool, world: String }
struct Handler: Decodable { var name: String, world: String, reply: String? }
struct Variant: Decodable { var name: String, scripts: [Script], styles: [String]?, handlers: [Handler]? }

@MainActor final class Replier: NSObject, WKScriptMessageHandlerWithReply {
    let value: String?
    static var count = 0
    init(_ value: String?) { self.value = value }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        Self.count += 1
        if value != nil, let body = message.body as? [String: Any], body["f"] as? Bool != true { replyHandler("", nil); return }
        replyHandler(value, nil)
    }
}

@MainActor final class Loader: NSObject, WKNavigationDelegate {
    var done: CheckedContinuation<Void, Never>?
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?.resume(); done = nil }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { done?.resume(); done = nil }
    func load(_ view: WKWebView, _ url: URL) async {
        await withCheckedContinuation { done = $0; view.load(URLRequest(url: url)) }
    }
}

struct Counters {
    var instructions = 0.0, cpu = 0.0, footprint = 0.0, wakeups = 0.0
    init(_ pid: pid_t) {
        var info = rusage_info_v6()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
        }
        guard status == 0 else { return }
        var base = mach_timebase_info()
        mach_timebase_info(&base)
        instructions = Double(info.ri_instructions)
        cpu = Double(info.ri_user_time + info.ri_system_time) * Double(base.numer) / Double(base.denom) / 1e6
        footprint = Double(info.ri_phys_footprint) / 1048576
        wakeups = Double(info.ri_pkg_idle_wkups + info.ri_interrupt_wkups)
    }
}

func world(_ name: String) -> WKContentWorld { name == "page" ? .page : .world(name: name) }

@MainActor func add(style css: String, to controller: WKUserContentController) {
    guard let type = NSClassFromString("_WKUserStyleSheet") as? NSObject.Type else { return }
    let make = NSSelectorFromString("initWithSource:forMainFrameOnly:")
    guard let method = class_getInstanceMethod(type, make),
          let raw = (type as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() else { return }
    typealias Init = @convention(c) (AnyObject, Selector, NSString, Bool) -> Unmanaged<AnyObject>
    let sheet = unsafeBitCast(method_getImplementation(method), to: Init.self)(raw, make, css as NSString, false).takeRetainedValue()
    controller.perform(NSSelectorFromString("_addUserStyleSheet:"), with: sheet)
}

@MainActor func run(_ variant: Variant, _ url: URL, idle: Double) async -> [String: Any] {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.mediaTypesRequiringUserActionForPlayback = .audio
    // A page without a window is hidden, and a hidden page's timers run once a second: not here.
    for name in ["_setHiddenPageDOMTimerThrottlingEnabled:", "_setPageVisibilityBasedProcessSuppressionEnabled:"] {
        let selector = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(WKPreferences.self, selector) else { continue }
        typealias SetBool = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method_getImplementation(method), to: SetBool.self)(configuration.preferences, selector, false)
    }
    let controller = configuration.userContentController
    for s in variant.scripts {
        controller.addUserScript(WKUserScript(source: s.source, injectionTime: s.time == 0 ? .atDocumentStart : .atDocumentEnd,
                                              forMainFrameOnly: s.main, in: world(s.world)))
    }
    for css in variant.styles ?? [] { add(style: css, to: controller) }
    for h in variant.handlers ?? [] { controller.addScriptMessageHandler(Replier(h.reply), contentWorld: world(h.world), name: h.name) }
    let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 820), configuration: configuration)
    let loader = Loader()
    view.navigationDelegate = loader
    let pid = { (view.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0 }
    func settle(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    func collect() async {
        configuration.processPool.perform(NSSelectorFromString("_garbageCollectJavaScriptObjectsForTesting"))
        await settle(0.5)
    }
    // Cold: a page without scripts of its own in the process first, so process start is left out.
    let blank = URL(string: "/blank.html", relativeTo: url)!
    var result: [String: Any] = ["variant": variant.name]
    await loader.load(view, blank)
    await settle(0.4)
    let a = Counters(pid())
    let first = pid()
    await loader.load(view, url)
    await settle(1.0)
    let b = Counters(pid())
    // Warm: the same page again and again in that process.
    let rounds = 8
    for _ in 0..<rounds { await loader.load(view, url); await settle(0.15) }
    await settle(0.6)
    let c = Counters(pid())
    await collect(); await collect()
    let d = Counters(pid())
    result["blank_mi"] = a.instructions / 1e6
    result["cold_mi"] = (b.instructions - a.instructions) / 1e6
    result["cold_cpu"] = b.cpu - a.cpu
    result["warm_mi"] = (c.instructions - b.instructions) / 1e6 / Double(rounds)
    result["warm_cpu"] = (c.cpu - b.cpu) / Double(rounds)
    result["cold_mb"] = b.footprint
    result["warm_mb"] = c.footprint
    result["gc_mb"] = d.footprint
    result["same_process"] = first == pid()
    if idle > 0 {
        let e = Counters(pid())
        await settle(idle)
        let f = Counters(pid())
        result["idle_cpu"] = f.cpu - e.cpu
        result["idle_wakeups"] = f.wakeups - e.wakeups
        result["idle_mi"] = (f.instructions - e.instructions) / 1e6
    }
    // `window.__probe` of the page (typing, scrolling, DOM churn): an async function that returns numbers.
    if let probe = try? await view.callAsyncJavaScript("return window.__probe ? await window.__probe() : null", contentWorld: .page) as? [String: Any] {
        let before = Counters(pid())
        _ = try? await view.callAsyncJavaScript("return await window.__probe()", contentWorld: .page)
        result["probe"] = probe
        result["probe_mi"] = (Counters(pid()).instructions - before.instructions) / 1e6
    }
    view.perform(NSSelectorFromString("_close"))
    return result
}

let args = CommandLine.arguments
guard args.count >= 4, let url = URL(string: args[2]), let reps = Int(args[3]),
      let variants = try? JSONDecoder().decode([Variant].self, from: Data(contentsOf: URL(fileURLWithPath: args[1]))) else {
    FileHandle.standardError.write(Data("usage: frameprobe <variants.json> <page url> <reps> [idle seconds]\n".utf8))
    exit(2)
}
let idle = args.count > 4 ? Double(args[4]) ?? 0 : 0
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
Task { @MainActor in
    for rep in 0..<reps {
        // Alternate the order, so a drift of the machine hits every variant alike.
        for variant in rep % 2 == 0 ? variants : variants.reversed() {
            let result = await run(variant, url, idle: idle)
            if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) {
                print(String(decoding: data, as: UTF8.self)); fflush(stdout)
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }
    exit(0)
}
app.run()
