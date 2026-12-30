// Research tool: what WebKit process settings cost in memory and time, on real or local pages.
// Off-screen (never activates, muted), one window; each page is shown, scrolled, then hidden like a background tab.
//
//   weblab [jsc=<folder with JSC.config>] [related=1] [dwell=<s>] [settle=<s>] [uuid=<data store>] [scroll=0] <url> …
//
// related=1: a page shares the web content process of an open page of the same site (`_relatedWebView`).
// Engine options go in the environment: __XPC_JSC_<option>=… ./weblab … (setenv in the app is too late: libxpc reads it at launch).
// keep=<n>, switch=1: see below. Prints one JSON line: per page load time and footprints (MB), totals after the visit and after `settle` s.
import AppKit
import WebKit

final class BackgroundApplication: NSApplication {
    override func activate(ignoringOtherApps flag: Bool) {}
    override func activate() {}
}
final class ParkedWindow: NSWindow {
    override func constrainFrameRect(_ r: NSRect, to screen: NSScreen?) -> NSRect { r }
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
var options: [String: String] = [:], urls: [URL] = []
for a in CommandLine.arguments.dropFirst() {
    if a.hasPrefix("http") { urls.append(URL(string: a)!) }
    else { let p = a.split(separator: "=", maxSplits: 1).map(String.init); options[p[0]] = p.count > 1 ? p[1] : "1" }
}
let dwell = Double(options["dwell"] ?? "8")!, settle = Double(options["settle"] ?? "20")!
let app = BackgroundApplication.shared
app.setActivationPolicy(.prohibited)

func footprint(_ pid: pid_t) -> Double {
    var info = rusage_info_v6()
    let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) } }
    return r == 0 ? Double(info.ri_phys_footprint) / 1048576 : 0
}
func cpu(_ pid: pid_t) -> Double {
    var info = rusage_info_v6(), tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) } }
    return r == 0 ? Double(info.ri_user_time + info.ri_system_time) * Double(tb.numer) / Double(tb.denom) / 1e6 : 0
}
func pid(_ v: WKWebView) -> pid_t { (v.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0 }
func site(_ u: URL?) -> String { (u?.host ?? "").split(separator: ".").suffix(2).joined(separator: ".") }

final class Loader: NSObject, WKNavigationDelegate {
    var done: CheckedContinuation<Void, Never>?
    func finish() { done?.resume(); done = nil }
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { finish() }
    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { finish() }
    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { finish() }
}
let store = WKWebsiteDataStore(forIdentifier: UUID(uuidString: options["uuid"] ?? "5E1F0B1E-7A51-4B7E-9E55-0A1B2C3D4E5F")!)
let pool = WKProcessPool()
if let dir = options["jsc"] { pool.perform(NSSelectorFromString("_setJavaScriptConfigurationDirectory:"), with: URL(fileURLWithPath: dir, isDirectory: true)) }
typealias SetCacheModel = @convention(c) (UnsafeRawPointer, UInt32) -> Void
if let s = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "WKContextSetCacheModel") {
    unsafeBitCast(s, to: SetCacheModel.self)(Unmanaged.passUnretained(pool).toOpaque(), 2)
}
let safari = (NSDictionary(contentsOfFile: "/Applications/Safari.app/Contents/Info.plist")?["CFBundleShortVersionString"] as? String) ?? "27.0"
let screen = NSScreen.screens.map(\.frame).reduce(NSRect.zero) { $0.union($1) }
let window = ParkedWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
window.setFrameOrigin(NSPoint(x: screen.maxX + 16_000, y: screen.minY))
window.orderBack(nil)
var views: [WKWebView] = []

@MainActor func make(_ url: URL) -> WKWebView {
    let c = WKWebViewConfiguration()
    c.setValue(pool, forKey: "processPool")
    c.websiteDataStore = store
    c.applicationNameForUserAgent = "Version/\(safari) Safari/605.1.15"
    c.mediaTypesRequiringUserActionForPlayback = .all
    c.preferences.inactiveSchedulingPolicy = .suspend
    let waits = NSSelectorFromString("_setWaitsForPaintAfterViewDidMoveToWindow:")
    unsafeBitCast(c.method(for: waits), to: (@convention(c) (AnyObject, Selector, Bool) -> Void).self)(c, waits, false)
    if options["related"] == "1", let same = views.first(where: { site($0.url) == site(url) }) {
        c.perform(NSSelectorFromString("_setRelatedWebView:"), with: same)
    }
    let v = WKWebView(frame: window.contentView!.bounds, configuration: c)
    let mute = NSSelectorFromString("_setPageMuted:")
    unsafeBitCast(v.method(for: mute), to: (@convention(c) (AnyObject, Selector, UInt) -> Void).self)(v, mute, 1)
    let occ = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
    unsafeBitCast(v.method(for: occ), to: (@convention(c) (AnyObject, Selector, Bool) -> Void).self)(v, occ, false)
    return v
}
@MainActor func evaluated(_ v: WKWebView) async -> String {
    guard let code = options["eval"] else { return "" }
    return (try? await v.evaluateJavaScript("String(\(code))")) as? String ?? "error"
}
func content() -> [pid_t] { Array(Set(views.map(pid).filter { $0 > 0 })).sorted() }

Task { @MainActor in
    var pages: [[String: Any]] = []
    for url in urls {
        let v = make(url), loader = Loader()
        v.navigationDelegate = loader
        window.contentView!.subviews.forEach { $0.removeFromSuperview() }
        window.contentView!.addSubview(v)
        window.makeFirstResponder(v)
        views.append(v)
        let start = Date()
        let timeout = Task { @MainActor in try? await Task.sleep(for: .seconds(20)); if !Task.isCancelled { loader.finish() } }
        await withCheckedContinuation { loader.done = $0; v.load(URLRequest(url: url)) }
        timeout.cancel()
        let load = Date().timeIntervalSince(start) * 1000
        var peak = 0.0, p = pid(v)
        let steps = Int(dwell / 0.5)
        for i in 0..<steps {
            if options["scroll"] != "0" { v.evaluateJavaScript("window.scrollBy(0, \(i < steps * 2 / 3 ? 500 : -900)); 0", completionHandler: nil) }
            try? await Task.sleep(for: .seconds(0.5))
            p = pid(v); peak = max(peak, footprint(p))
        }
        let timing = (try? await v.evaluateJavaScript("JSON.stringify([performance.getEntriesByName('first-contentful-paint')[0]?.startTime|0, (performance.timing.loadEventEnd-performance.timing.navigationStart)])")) as? String ?? ""
        pages.append(["url": url.absoluteString, "load": Int(load), "timing": timing, "pid": p, "visited": footprint(p), "eval": await evaluated(v), "peak": peak, "cpu": Int(cpu(p))])
    }
    let after = content().map(footprint)
    try? await Task.sleep(for: .seconds(settle))
    // keep=<n>: WebKit's suspension memory release for every hidden page but the n most recent (Kite's releaseHiddenTabMemory).
    if let keep = options["keep"].flatMap(Int.init) {
        let shownPid = pid(views.last!)
        for v in views.dropLast(1 + keep) where pid(v) != shownPid {
            let suspend = NSSelectorFromString("_processWillSuspendForTesting:")
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let block: @convention(block) () -> Void = { c.resume() }
                unsafeBitCast(v.method(for: suspend), to: (@convention(c) (AnyObject, Selector, @convention(block) () -> Void) -> Void).self)(v, suspend, block)
            }
            v.perform(NSSelectorFromString("_processDidResumeForTesting"))
        }
        try? await Task.sleep(for: .seconds(3))
    }
    let later = content().map(footprint)
    let gpu = footprint((views[0].value(forKey: "_gpuProcessIdentifier") as? NSNumber)?.int32Value ?? 0)
    let network = footprint((store.value(forKey: "_networkProcessIdentifier") as? NSNumber)?.int32Value ?? 0)
    // switch=1: time until each hidden page is on screen again.
    var switches: [Int] = []
    if options["switch"] == "1" {
        for v in views.dropLast() {
            let start = Date()
            window.contentView!.subviews.forEach { $0.removeFromSuperview() }
            window.contentView!.addSubview(v)
            let next = NSSelectorFromString("_doAfterNextPresentationUpdate:")
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let block: @convention(block) () -> Void = { c.resume() }
                unsafeBitCast(v.method(for: next), to: (@convention(c) (AnyObject, Selector, @convention(block) () -> Void) -> Void).self)(v, next, block)
            }
            switches.append(Int(Date().timeIntervalSince(start) * 1000))
            try? await Task.sleep(for: .seconds(0.7))
        }
    }
    let out: [String: Any] = ["pages": pages, "processes": content().count, "after": after.reduce(0, +), "later": later.reduce(0, +), "gpu": gpu, "network": network, "switch": switches,
                              "peaks": pages.map { $0["peak"] as! Double }.reduce(0, +), "cpu": content().map(cpu).reduce(0, +)]
    print(String(decoding: try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]), as: UTF8.self))
    exit(0)
}
app.run()
