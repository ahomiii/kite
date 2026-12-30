// Reference browser for scripts/bench-pages.sh: one plain WKWebView (WebKit's
// defaults, Safari's user agent) in a window parked like Kite's background mode
// (fully off-screen, well past the right edge of every display: not even an edge is
// visible; behind everything, never activated; the web view ignores window occlusion
// so the page renders as if visible, exactly like Kite's test windows). It is
// what Safari's engine costs for a page with nothing added, so Kite's web content
// process can be compared with it on real sites without touching the user's Safari.
//
//   plainweb <url> <website data store UUID> [active] [jsc=<folder>] [rules=<list.json>] [<WebKit feature key>=0|1 …]
//
// `active`: the window tells WebKit it is the key window, like the front window of a browser in
// use (opportunistic garbage collection only runs then); it stays parked and never takes focus.
// `jsc`: a folder with a JSC.config (JavaScriptCore's own options), to see what its defaults leave.
// `rules`: a content rule list in front of the page, to see what its rules cost the page (compiled
// next to the file, once per content).
// Feature keys (`+[WKPreferences _features]`): what one engine setting is worth (bench-web.sh).
//
// Prints "load <ms>" at the first main-frame `didFinish`; quits on SIGTERM.
import AppKit
import WebKit

final class Loader: NSObject, WKNavigationDelegate {
    let start = Date()
    var reported = false
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !reported else { return }
        reported = true
        print("load \(Int(Date().timeIntervalSince(start) * 1000))")
        fflush(stdout)
    }
}

/// Never the front app, whatever asks for it: in front, it would take what the user types.
final class BackgroundApplication: NSApplication {
    override func activate(ignoringOtherApps flag: Bool) {}
    override func activate() {}
}

let args = CommandLine.arguments
guard args.count >= 3, let url = URL(string: args[1]), let id = UUID(uuidString: args[2]) else {
    FileHandle.standardError.write(Data("usage: plainweb <url> <store uuid>\n".utf8))
    exit(2)
}
let app = BackgroundApplication.shared
// Before anything else touches the app. An `.accessory` app still became the front app now and then at
// launch and took the user's keystrokes; a `.prohibited` one can't.
app.setActivationPolicy(.prohibited)
guard app.activationPolicy() == .prohibited else { exit(3) }
let screen = NSScreen.screens.map(\.frame).reduce(NSRect.zero) { $0.union($1) }
let actsAsKey = args.dropFirst(3).contains("active")
final class ParkedWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override var isKeyWindow: Bool { actsAsKey }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
let window = ParkedWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                          styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
let configuration = WKWebViewConfiguration()
configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: id)
let safari = (NSDictionary(contentsOfFile: "/Applications/Safari.app/Contents/Info.plist")?["CFBundleShortVersionString"] as? String) ?? "27.0"
configuration.applicationNameForUserAgent = "Version/\(safari) Safari/605.1.15"
// Safari's default ("stop media with sound"), as in Kite: no sound on the user's machine.
configuration.mediaTypesRequiringUserActionForPlayback = .audio
var rulesPath: String?
for item in args.dropFirst(3) {
    let pair = item.split(separator: "=").map(String.init)
    guard pair.count == 2 else { continue }
    if pair[0] == "rules" { rulesPath = pair[1]; continue }
    if pair[0] == "jsc" {
        configuration.processPool.perform(NSSelectorFromString("_setJavaScriptConfigurationDirectory:"), with: URL(fileURLWithPath: pair[1], isDirectory: true))
        continue
    }
    let list = NSSelectorFromString("_features"), set = NSSelectorFromString("_setEnabled:forFeature:")
    guard let features = (WKPreferences.self as AnyObject).perform(list)?.takeUnretainedValue() as? [NSObject],
          let feature = features.first(where: { $0.value(forKey: "key") as? String == pair[0] }),
          let method = class_getInstanceMethod(WKPreferences.self, set) else {
        FileHandle.standardError.write(Data("no such feature: \(pair[0])\n".utf8))
        exit(2)
    }
    typealias Setter = @convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void
    unsafeBitCast(method_getImplementation(method), to: Setter.self)(configuration.preferences, set, pair[1] == "1", feature)
}
let webView = WKWebView(frame: window.contentView!.bounds, configuration: configuration)
webView.autoresizingMask = [.width, .height]
let loader = Loader()
webView.navigationDelegate = loader
window.contentView!.addSubview(webView)
// Off-screen windows count as occluded and WebKit would stop rendering: ignore occlusion
// (the SPI Kite's test mode uses; without it the page simply isn't painted).
let occlusion = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
if let method = class_getInstanceMethod(WKWebView.self, occlusion) {
    typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
    unsafeBitCast(method_getImplementation(method), to: Setter.self)(webView, occlusion, false)
}
window.setFrameOrigin(NSPoint(x: screen.maxX + 16_000, y: screen.minY))
window.orderBack(nil)
if actsAsKey {
    window.makeFirstResponder(webView)
    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
}
if let rulesPath, let json = try? String(contentsOfFile: rulesPath, encoding: .utf8) {
    let file = URL(fileURLWithPath: rulesPath)
    let store = WKContentRuleListStore(url: file.deletingLastPathComponent().appendingPathComponent("compiled"))!
    let name = "\(file.deletingPathExtension().lastPathComponent)-\(json.utf8.count)"
    let add: (WKContentRuleList) -> Void = { configuration.userContentController.add($0); webView.load(URLRequest(url: url)) }
    store.lookUpContentRuleList(forIdentifier: name) { list, _ in
        if let list { add(list); return }
        store.compileContentRuleList(forIdentifier: name, encodedContentRuleList: json) { list, error in
            guard let list else { FileHandle.standardError.write(Data("rules: \(String(describing: error))\n".utf8)); exit(2) }
            add(list)
        }
    }
} else {
    webView.load(URLRequest(url: url))
}
signal(SIGTERM, SIG_IGN)
let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
term.setEventHandler { exit(0) }
term.resume()
app.run()
