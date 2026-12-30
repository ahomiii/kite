// Research tool: a hidden preload of a same-site link, in a web content process of its own (Kite today)
// against the source page's process (`_relatedWebView`). Off-screen, muted, never activates.
//
//   preloadlab <source url> <link url> related=0|1 [n=<rounds>] [uuid=…]
//
// Per round: source page shown and settled, the link loaded in a hidden web view (time to commit, first
// layout and load), the memory it added, the longest gap between the source page's timer ticks while it
// loaded (what the user would feel as a hitch), then the hidden page shown (time to its next frame).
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
let app = BackgroundApplication.shared
app.setActivationPolicy(.prohibited)
func footprint(_ pid: pid_t) -> Double {
    var info = rusage_info_v6()
    let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) } }
    return r == 0 ? Double(info.ri_phys_footprint) / 1048576 : 0
}
func pid(_ v: WKWebView) -> pid_t { (v.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0 }
final class Loader: NSObject, WKNavigationDelegate {
    var start = Date(), commit = 0.0, layout = 0.0, load = 0.0
    var done: CheckedContinuation<Void, Never>?
    func ms() -> Double { Date().timeIntervalSince(start) * 1000 }
    func finish() { done?.resume(); done = nil }
    func webView(_ w: WKWebView, didCommit n: WKNavigation!) { commit = ms() }
    @objc(_webView:renderingProgressDidChange:) func progress(_ w: WKWebView, _ e: UInt) { if e & 2 != 0, layout == 0 { layout = ms() } }
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) { load = ms(); finish() }
    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { finish() }
    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { finish() }
}
let store = WKWebsiteDataStore(forIdentifier: UUID(uuidString: options["uuid"] ?? "5E1F0B1E-7A51-4B7E-9E55-0A1B2C3D4E5F")!)
let pool = WKProcessPool()
typealias SetCacheModel = @convention(c) (UnsafeRawPointer, UInt32) -> Void
if let s = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "WKContextSetCacheModel") {
    unsafeBitCast(s, to: SetCacheModel.self)(Unmanaged.passUnretained(pool).toOpaque(), 2)
}
if let dir = options["jsc"] { pool.perform(NSSelectorFromString("_setJavaScriptConfigurationDirectory:"), with: URL(fileURLWithPath: dir, isDirectory: true)) }
let screen = NSScreen.screens.map(\.frame).reduce(NSRect.zero) { $0.union($1) }
let window = ParkedWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
window.setFrameOrigin(NSPoint(x: screen.maxX + 16_000, y: screen.minY))
window.orderBack(nil)

@MainActor func make(related: WKWebView?) -> WKWebView {
    let c = WKWebViewConfiguration()
    c.setValue(pool, forKey: "processPool")
    c.websiteDataStore = store
    c.applicationNameForUserAgent = "Version/27.2 Safari/605.1.15"
    c.mediaTypesRequiringUserActionForPlayback = .all
    c.preferences.inactiveSchedulingPolicy = .suspend
    let waits = NSSelectorFromString("_setWaitsForPaintAfterViewDidMoveToWindow:")
    unsafeBitCast(c.method(for: waits), to: (@convention(c) (AnyObject, Selector, Bool) -> Void).self)(c, waits, false)
    if let related { c.perform(NSSelectorFromString("_setRelatedWebView:"), with: related) }
    let v = WKWebView(frame: window.contentView!.bounds, configuration: c)
    let mute = NSSelectorFromString("_setPageMuted:")
    unsafeBitCast(v.method(for: mute), to: (@convention(c) (AnyObject, Selector, UInt) -> Void).self)(v, mute, 1)
    let occ = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
    unsafeBitCast(v.method(for: occ), to: (@convention(c) (AnyObject, Selector, Bool) -> Void).self)(v, occ, false)
    let milestones = NSSelectorFromString("_setObservedRenderingProgressEvents:")
    unsafeBitCast(v.method(for: milestones), to: (@convention(c) (AnyObject, Selector, UInt) -> Void).self)(v, milestones, 2)
    return v
}
@MainActor func load(_ v: WKWebView, _ url: URL, _ loader: Loader) async {
    v.navigationDelegate = loader
    let timeout = Task { @MainActor in try? await Task.sleep(for: .seconds(20)); if !Task.isCancelled { loader.finish() } }
    loader.start = Date()
    await withCheckedContinuation { loader.done = $0; v.load(URLRequest(url: url)) }
    timeout.cancel()
}
let related = options["related"] == "1", rounds = Int(options["n"] ?? "5")!
Task { @MainActor in
    var rows: [[String: Any]] = []
    for _ in 0..<rounds {
        let source = make(related: nil), first = Loader()
        window.contentView!.addSubview(source)
        await load(source, urls[0], first)
        try? await Task.sleep(for: .seconds(5))
        _ = try? await source.evaluateJavaScript("window.__gap = 0; window.__last = performance.now(); (function t() { const n = performance.now(); __gap = Math.max(__gap, n - __last); __last = n; setTimeout(t, 4); })(); 0")
        try? await Task.sleep(for: .seconds(0.3))
        _ = try? await source.evaluateJavaScript("__gap = 0")
        let before = footprint(pid(source))
        let hidden = make(related: related ? source : nil), loader = Loader()
        await load(hidden, urls[1], loader)
        let gap = (try? await source.evaluateJavaScript("__gap")) as? Double ?? -1
        try? await Task.sleep(for: .seconds(1.5))
        let shared = pid(hidden) == pid(source)
        let added = shared ? footprint(pid(source)) - before : footprint(pid(hidden)) + footprint(pid(source)) - before
        let shown = Date()
        source.removeFromSuperview()
        window.contentView!.addSubview(hidden)
        let next = NSSelectorFromString("_doAfterNextPresentationUpdate:")
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let block: @convention(block) () -> Void = { c.resume() }
            unsafeBitCast(hidden.method(for: next), to: (@convention(c) (AnyObject, Selector, @convention(block) () -> Void) -> Void).self)(hidden, next, block)
        }
        rows.append(["shared": shared, "commit": Int(loader.commit), "layout": Int(loader.layout), "load": Int(loader.load), "added": added, "gap": Int(gap),
                     "show": Int(Date().timeIntervalSince(shown) * 1000)])
        hidden.removeFromSuperview()
        for v in [hidden, source] { v.perform(NSSelectorFromString("_close")) }
        try? await Task.sleep(for: .seconds(1))
    }
    func median(_ k: String) -> Double { let s = rows.map { ($0[k] as? NSNumber)?.doubleValue ?? 0 }.sorted(); return s[s.count / 2] }
    print("related=\(related) shared=\(rows.allSatisfy { $0["shared"] as! Bool }) " + ["commit", "layout", "load", "added", "gap", "show"].map { "\($0) \(Int(median($0)))" }.joined(separator: "  "))
    print("   ", rows.map { "\($0["commit"]!)/\($0["layout"]!)/\($0["load"]!)/\(Int($0["added"] as! Double))/\($0["gap"]!)" }.joined(separator: " "))
    exit(0)
}
app.run()
